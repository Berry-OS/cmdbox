// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const u = @import("util.zig");
const input = @import("input.zig");
const Range = struct { first: usize, last: usize };
const same = u.same;
/// Sort the ranges, join overlapping and adjacent ones, and invert them for --complement.
fn normalize(ranges: *u.Vec(Range), complement: bool) []const Range {
    const S = struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.first < b.first;
        }
    };
    u.sort(Range, ranges.items, {}, S.less);
    var n: usize = 0;
    for (ranges.items) |r| {
        if (n > 0 and r.first <= ranges.items[n - 1].last +| 1) {
            ranges.items[n - 1].last = @max(ranges.items[n - 1].last, r.last);
        } else {
            ranges.items[n] = r;
            n += 1;
        }
    }
    if (!complement) return ranges.items[0..n];
    var gaps = u.Vec(Range).init(u.alloc);
    var from: usize = 1;
    for (ranges.items[0..n]) |r| {
        if (r.first > from) gaps.push(.{ .first = from, .last = r.first - 1 });
        if (r.last == std.math.maxInt(usize)) return gaps.items;
        from = r.last + 1;
    }
    gaps.push(.{ .first = from, .last = std.math.maxInt(usize) });
    return gaps.items;
}
fn runInner(args: []const []const u8) u8 {
    var ranges = u.Vec(Range).init(u.alloc);
    var files = u.Vec([]const u8).init(u.alloc);
    var fields = false;
    var mode_set = false;
    var complement = false;
    var suppress = false;
    var delimiter_set = false;
    var delimiter: u8 = '\t';
    var record_delimiter: u8 = '\n';
    var output_delimiter: ?[]const u8 = null;
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options and same(arg, "--")) {
            options = false;
            continue;
        }
        if (options and std.mem.startsWith(u8, arg, "--")) {
            if (same(arg, "--complement")) {
                complement = true;
                continue;
            }
            if (same(arg, "--only-delimited")) {
                suppress = true;
                continue;
            }
            if (same(arg, "--zero-terminated")) {
                record_delimiter = 0;
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, arg, '=');
            const name = arg[0 .. eq orelse arg.len];
            const value = if (eq) |at| arg[at + 1 ..] else blk: {
                i += 1;
                if (i == args.len) return bad();
                break :blk args[i];
            };
            if (same(name, "--fields") or same(name, "--bytes") or same(name, "--characters")) {
                if (mode_set) return bad();
                mode_set = true;
                fields = same(name, "--fields");
                if (!parseRanges(value, &ranges)) return bad();
            } else if (same(name, "--delimiter")) {
                if (value.len > 1) return bad();
                delimiter_set = true;
                delimiter = if (value.len == 0) 0 else value[0];
            } else if (same(name, "--output-delimiter")) output_delimiter = if (value.len == 0) &.{0} else value else return bad();
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            var k: usize = 1;
            while (k < arg.len) : (k += 1) switch (arg[k]) {
                's' => suppress = true,
                'z' => record_delimiter = 0,
                'n' => {},
                'b', 'c', 'f', 'd' => |flag| {
                    const value = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                        i += 1;
                        if (i == args.len) return bad();
                        break :blk args[i];
                    };
                    if (flag == 'd') {
                        if (value.len > 1) return bad();
                        delimiter_set = true;
                        delimiter = if (value.len == 0) 0 else value[0];
                    } else {
                        if (mode_set) return bad();
                        mode_set = true;
                        fields = flag == 'f';
                        if (!parseRanges(value, &ranges)) return bad();
                    }
                    break;
                },
                else => return bad(),
            };
            continue;
        }
        files.push(arg);
    }
    if (!mode_set or (!fields and (suppress or delimiter_set))) return bad();
    if (files.items.len == 0) files.push("-");
    const spans = normalize(&ranges, complement);
    const separator = [_]u8{delimiter};
    const ending = [_]u8{record_delimiter};
    var failed = false;
    for (files.items) |name| {
        var rd = input.Reader.open(name, false, record_delimiter) orelse {
            failed = true;
            continue;
        };
        defer rd.close();
        defer if (rd.failed) {
            failed = true;
        };
        while (rd.next()) |record| {
            if (fields) {
                if (std.mem.indexOfScalar(u8, record.text, delimiter) == null) {
                    if (!suppress) {
                        u.out(record.text);
                        u.out(&ending);
                    }
                    continue;
                }
                const text = record.text;
                const joined = output_delimiter == null; // neighbours can be copied together
                var at: usize = 0; // start of field `number`
                var number: usize = 1;
                var emitted = false;
                line: for (spans) |span| {
                    while (number < span.first) : (number += 1) at = fieldEnd(text, at, delimiter) + 1;
                    if (at > text.len) break;
                    if (joined) {
                        const from = at;
                        while (number <= span.last and at <= text.len) : (number += 1) at = if (span.last == std.math.maxInt(usize)) text.len + 1 else fieldEnd(text, at, delimiter) + 1;
                        if (emitted) u.out(&separator);
                        emitted = true;
                        u.out(text[from .. at - 1]);
                    } else while (number <= span.last) : (number += 1) {
                        if (at > text.len) break :line;
                        const end = fieldEnd(text, at, delimiter);
                        if (emitted) u.out(output_delimiter.?);
                        emitted = true;
                        u.out(text[at..end]);
                        at = end + 1;
                    }
                }
            } else for (spans, 0..) |span, k| {
                if (span.first > record.text.len) break;
                if (k > 0) if (output_delimiter) |d| u.out(d);
                u.out(record.text[span.first - 1 .. @min(span.last, record.text.len)]);
            }
            u.out(&ending);
        }
    }
    return if (failed) 1 else 0;
}
/// End of the field starting at `from`; stays at text.len once the text is used up.
inline fn fieldEnd(text: []const u8, from: usize, delimiter: u8) usize {
    var i = from;
    while (i < text.len and text[i] != delimiter) i += 1;
    return @max(i, @min(from, text.len));
}
fn parseRanges(list: []const u8, ranges: *u.Vec(Range)) bool {
    var parts = std.mem.splitAny(u8, list, ", \t");
    const before = ranges.items.len;
    while (parts.next()) |part| {
        for (part) |byte| if (!std.ascii.isDigit(byte) and byte != '-') return false;
        var first: usize = 1;
        var last: usize = std.math.maxInt(usize);
        if (std.mem.indexOfScalar(u8, part, '-')) |at| {
            if (at == 0 and part.len == 1) return false;
            if (at > 0) first = std.fmt.parseInt(usize, part[0..at], 10) catch return false;
            if (at + 1 < part.len) last = std.fmt.parseInt(usize, part[at + 1 ..], 10) catch return false;
        } else {
            first = std.fmt.parseInt(usize, part, 10) catch return false;
            last = first;
        }
        if (first == 0 or last < first) return false;
        ranges.push(.{ .first = first, .last = last });
    }
    return before != ranges.items.len;
}
fn bad() u8 {
    u.errf("cut: invalid option or range\n", .{});
    return 1;
}

pub fn run(args: []const []const u8) u8 {
    const g = @import("getopt.zig");
    const spec = g.Spec{
        .prog = "cut",
        .short = "bcdfnsz",
        .short_arg = "bcdf",
        .long = &.{ "bytes", "characters", "delimiter", "fields", "complement", "only-delimited", "output-delimiter", "zero-terminated" },
        .long_arg = &.{ "bytes", "characters", "delimiter", "fields", "output-delimiter" },
        .help = "Usage: cut OPTION... [FILE]...\nPrint selected parts of lines from each FILE to standard output.\n",
    };
    switch (g.normalize(spec, args)) {
        .exit => |code| return code,
        .args => |a| return runInner(a),
    }
}
