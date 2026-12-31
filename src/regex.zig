// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// POSIX BRE/ERE engine supplied by statically linked musl.
const std = @import("std");
const u = @import("util.zig");
const c = @cImport({
    @cInclude("regex.h");
});
pub const Span = struct { start: usize, end: usize };
pub const Match = struct { start: usize, end: usize, groups: [10]?struct { start: usize, end: usize } };
/// Patterns without any special character need no regex engine, just a substring search.
pub fn isLiteral(pattern: []const u8) bool {
    for (pattern) |ch| {
        if (ch >= 0x80 or ch < ' ' or std.mem.indexOfScalar(u8, "\\.[]()*+?{}|^$", ch) != null) return false;
    }
    return pattern.len > 0;
}
var scratch: []u8 = &.{};
pub const Regex = struct {
    compiled: c.regex_t,
    pub fn init(pattern: []const u8, extended: bool, insensitive: bool) ?Regex {
        var result: Regex = undefined;
        const flags: c_int = (if (extended) @as(c_int, c.REG_EXTENDED) else 0) | (if (insensitive) @as(c_int, c.REG_ICASE) else 0);
        const text = u.zstr(pattern);
        defer u.alloc.free(text);
        const rc = c.regcomp(&result.compiled, text, flags);
        if (rc != 0) {
            var message: [256]u8 = undefined;
            _ = c.regerror(rc, &result.compiled, &message, message.len);
            u.errf("regular expression: {s}\n", .{std.mem.sliceTo(&message, 0)});
            return null;
        }
        return result;
    }
    pub fn deinit(self: *Regex) void {
        c.regfree(&self.compiled);
    }
    /// NUL-terminated copy of `s` in a reusable scratch buffer (avoids a malloc/free per line)
    fn scratchZ(s: []const u8) [*:0]const u8 {
        if (s.len + 1 > scratch.len) {
            if (scratch.len > 0) u.alloc.free(scratch);
            scratch = u.alloc.alloc(u8, @max(s.len + 1, scratch.len *| 2, 4096)) catch @panic("oom");
        }
        @memcpy(scratch[0..s.len], s);
        scratch[s.len] = 0;
        return @ptrCast(scratch.ptr);
    }
    /// overall match span only: no submatch bookkeeping, so regexec is cheaper
    pub fn span(self: *const Regex, input: []const u8, offset: usize) ?struct { start: usize, end: usize } {
        if (offset > input.len) return null;
        const text = scratchZ(input[offset..]);
        var m: [1]c.regmatch_t = undefined;
        if (c.regexec(&self.compiled, text, 1, &m, if (offset == 0) 0 else c.REG_NOTBOL) != 0) return null;
        return .{ .start = offset + @as(usize, @intCast(m[0].rm_so)), .end = offset + @as(usize, @intCast(m[0].rm_eo)) };
    }
    /// like span() but the subject is a prefix of a longer line: '$' must not match at its end
    pub fn spanLimit(self: *const Regex, input: []const u8, offset: usize) ?struct { start: usize, end: usize } {
        if (offset > input.len) return null;
        const text = scratchZ(input[offset..]);
        var m: [1]c.regmatch_t = undefined;
        if (c.regexec(&self.compiled, text, 1, &m, c.REG_NOTEOL | (if (offset == 0) 0 else c.REG_NOTBOL)) != 0) return null;
        return .{ .start = offset + @as(usize, @intCast(m[0].rm_so)), .end = offset + @as(usize, @intCast(m[0].rm_eo)) };
    }
    /// Every group of the pattern, however many; the first is the whole match.
    pub fn parts(self: *const Regex, a: std.mem.Allocator, input: []const u8) ?[]?Span {
        const m = a.alloc(c.regmatch_t, self.compiled.re_nsub + 1) catch @panic("oom");
        if (c.regexec(&self.compiled, scratchZ(input), m.len, m.ptr, 0) != 0) return null;
        const r = a.alloc(?Span, m.len) catch @panic("oom");
        for (m, r) |x, *y| y.* = if (x.rm_so < 0) null else .{ .start = @intCast(x.rm_so), .end = @intCast(x.rm_eo) };
        return r;
    }
    pub fn find(self: *const Regex, input: []const u8, offset: usize) ?Match {
        if (offset > input.len) return null;
        const text = scratchZ(input[offset..]);
        var matches: [10]c.regmatch_t = undefined;
        if (c.regexec(&self.compiled, text, matches.len, &matches, if (offset == 0) 0 else c.REG_NOTBOL) != 0) return null;
        var result = Match{ .start = offset + @as(usize, @intCast(matches[0].rm_so)), .end = offset + @as(usize, @intCast(matches[0].rm_eo)), .groups = @splat(null) };
        for (matches, 0..) |m, i| if (m.rm_so >= 0) {
            result.groups[i] = .{ .start = offset + @as(usize, @intCast(m.rm_so)), .end = offset + @as(usize, @intCast(m.rm_eo)) };
        };
        return result;
    }
};
