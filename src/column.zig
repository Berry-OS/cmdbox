// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// column - arrange text in columns or as a table (util-linux)
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const term = @import("term.zig");
const bulk = @import("bulk.zig");

const opts = [_]g.Opt{
    .{ .name = "table", .key = 't' },
    .{ .name = "table-name", .key = 'n', .arg = .req },
    .{ .name = "table-order", .key = 'O', .arg = .req },
    .{ .name = "table-columns", .key = 'N', .arg = .req },
    .{ .name = "table-columns-limit", .key = 'l', .arg = .req },
    .{ .name = "table-noextreme", .key = 'E', .arg = .req },
    .{ .name = "table-noheadings", .key = 'd' },
    .{ .name = "table-maxout", .key = 'm' },
    .{ .name = "table-header-repeat", .key = 'e' },
    .{ .name = "table-hide", .key = 'H', .arg = .req },
    .{ .name = "table-right", .key = 'R', .arg = .req },
    .{ .name = "table-truncate", .key = 'T', .arg = .req },
    .{ .name = "keep-empty-lines", .key = 'L' },
    .{ .name = "json", .key = 'J' },
    .{ .name = "output-width", .key = 'c', .arg = .req },
    .{ .name = "output-separator", .key = 'o', .arg = .req },
    .{ .name = "separator", .key = 's', .arg = .req },
    .{ .name = "fillrows", .key = 'x' },
    .{ .name = "use-spaces", .key = 'S', .arg = .req },
    .{ .name = "help", .key = 'h' },
    .{ .name = "version", .key = 'V' },
};
const usage =
    \\Usage: column [options] [<file>...]
    \\Arrange lines in columns, or make a table of them.
    \\
    \\  -t, --table                    make a table
    \\  -N, --table-columns=NAMES      names of the columns
    \\  -n, --table-name=NAME          name of the table in JSON
    \\  -d, --table-noheadings         do not print the names
    \\  -O, --table-order=COLUMNS      order of the columns
    \\  -H, --table-hide=COLUMNS       leave out columns
    \\  -R, --table-right=COLUMNS      align to the right
    \\  -E, --table-noextreme=COLUMNS  long text does not widen the column
    \\  -T, --table-truncate=COLUMNS   may be cut to fit the width
    \\  -l, --table-columns-limit=N    the last column takes the rest of the line
    \\  -L, --keep-empty-lines         keep empty lines
    \\  -J, --json                     JSON output
    \\  -s, --separator=CHARS          input delimiters
    \\  -o, --output-separator=TEXT    between the columns (two spaces)
    \\  -c, --output-width=WIDTH       width of the output
    \\  -x, --fillrows                 fill rows before columns
    \\  -S, --use-spaces=N             at least N spaces between columns, no tabs
    \\
;

const Col = struct { name: []const u8 = "", width: usize = 0, min: usize = 0, right: bool = false, widest: usize = 0, hidden: bool = false, loose: bool = false, cut: bool = false };
var cols: u.Vec(Col) = undefined;

/// The columns of a list like "1,name,-"; null (and a message) if there is no such column.
fn pick(list: []const u8) ?[]usize {
    var res = u.Vec(usize).init(u.alloc);
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |item| {
        if (u.same(item, "0")) {
            for (0..cols.items.len) |i| res.push(i);
            continue;
        }
        const n = for (cols.items, 0..) |col, i| {
            if (u.same(col.name, item)) break i;
        } else k: {
            const v = std.fmt.parseInt(usize, item, 10) catch 0;
            if (v >= 1 and v <= cols.items.len) break :k v - 1;
            u.errf("column: undefined column name '{s}'\n", .{item});
            return null;
        };
        res.push(n);
    }
    return res.items;
}

pub fn run(args: []const []const u8) u8 {
    var p = g.Parser.init("column", args, &opts);
    var table = false;
    var json = false;
    var name: []const u8 = "table";
    var names: ?[]const u8 = null;
    var order: ?[]const u8 = null;
    var hide: ?[]const u8 = null;
    var right: ?[]const u8 = null;
    var loose: ?[]const u8 = null;
    var cut: ?[]const u8 = null;
    var limit: usize = 0;
    var headings = true;
    var keep = false;
    var width: ?usize = null;
    var out_sep: []const u8 = "  ";
    var seps: ?[]const u8 = null;
    var rows_first = false;
    var spaces: usize = 0;
    var full = false;
    while (p.next() catch return 1) |it| switch (it.key) {
        't' => table = true,
        'n' => name = it.val.?,
        'O' => order = it.val.?,
        'N' => names = it.val.?,
        'l' => limit = std.fmt.parseInt(usize, it.val.?, 10) catch return bad("invalid columns limit argument", it.val.?),
        'E' => loose = it.val.?,
        'd' => headings = false,
        'm' => full = true,
        'e' => {},
        'H' => hide = it.val.?,
        'R' => right = it.val.?,
        'T' => cut = it.val.?,
        'L' => keep = true,
        'J' => {
            json = true;
            table = true;
        },
        'c' => width = if (u.same(it.val.?, "unlimited")) std.math.maxInt(usize) else std.fmt.parseInt(usize, it.val.?, 10) catch return bad("invalid columns argument", it.val.?),
        'o' => out_sep = it.val.?,
        's' => seps = it.val.?,
        'x' => rows_first = true,
        'S' => spaces = std.fmt.parseInt(usize, it.val.?, 10) catch return bad("invalid spaces argument", it.val.?),
        'h' => {
            u.out(usage);
            return 0;
        },
        else => {
            u.out("column (cmdbox)\n");
            return 0;
        },
    };
    if (!table and (names != null or order != null or hide != null or right != null or json)) {
        u.err("column: option --table required for all --table-*\n");
        return 1;
    }
    if (json and names == null) {
        u.err("column: option --table-columns required for --json\n");
        return 1;
    }
    var rc: u8 = 0;
    if (p.operands.items.len == 0) p.operands.push("-");
    texts = .init(u.alloc);
    for (p.operands.items) |file| texts.push(bulk.Text.openNamed(file, bulk.budget() / 4) orelse {
        rc = 1;
        continue;
    });
    empty = if (!keep) .skip else if (table) .as_is else .bare;
    const was = u.beginBuffer();
    defer u.endBuffer(was);
    const total = width orelse term.columns();
    if (!table) {
        plainList(total, rows_first, spaces);
        return rc;
    }
    // ---- table
    cols = u.Vec(Col).init(u.alloc);
    if (names) |x| {
        var it = std.mem.splitScalar(u8, x, ',');
        while (it.next()) |n| cols.push(.{ .name = n });
    }
    // twice through the input: how wide the columns are, then the output
    var cells = u.Vec([]const u8).init(u.alloc);
    var rows = Items{};
    var count: usize = 0;
    while (rows.next()) |line| {
        count += 1;
        split(line, seps, limit, &cells);
        while (cols.items.len < cells.items.len) {
            if (json) {
                u.errf("column: line {d}: for JSON the name of the column {d} is required\n", .{ count, cols.items.len + 1 });
                return 1;
            }
            cols.push(.{});
        }
        if (!json) for (cells.items, cols.items[0..cells.items.len]) |cell, *col| {
            col.widest = @max(col.widest, term.width(cell));
        };
    }
    if (count == 0) return rc;
    rows = .{};
    if (right) |x| for (pick(x) orelse return 1) |i| {
        cols.items[i].right = true;
    };
    if (loose) |x| for (pick(x) orelse return 1) |i| {
        cols.items[i].loose = true;
    };
    if (cut) |x| for (pick(x) orelse return 1) |i| {
        cols.items[i].cut = true;
    };
    if (hide) |x| if (u.same(x, "-")) {
        for (cols.items) |*col| if (col.name.len == 0) {
            col.hidden = true;
        };
    } else for (pick(x) orelse return 1) |i| {
        cols.items[i].hidden = true;
    };
    // wanted columns first, then the others
    var seq = u.Vec(usize).init(u.alloc);
    if (order) |x| for (pick(x) orelse return 1) |i| {
        if (std.mem.indexOfScalar(usize, seq.items, i) == null) seq.push(i);
    };
    for (0..cols.items.len) |i| if (std.mem.indexOfScalar(usize, seq.items, i) == null) seq.push(i);
    var shown = u.Vec(usize).init(u.alloc);
    for (seq.items) |i| if (!cols.items[i].hidden) shown.push(i);
    if (json) {
        var o = u.Vec(u8).init(u.alloc);
        o.pushSlice("{\n   ");
        term.json(&o, name);
        o.pushSlice(": [\n      {\n");
        while (rows.next()) |line| {
            split(line, seps, limit, &cells);
            if (o.items.len == 0) o.pushSlice(",{\n");
            jsonRow(&o, cells.items, shown.items);
            u.out(o.items);
            o.items.len = 0;
        }
        u.out("\n   ]\n}\n");
        return rc;
    }
    const heading = headings and names != null;
    var sum: usize = 0;
    for (cols.items) |*col| {
        if (heading) col.width = term.width(col.name);
        col.min = col.width;
        col.width = @max(col.width, col.widest);
        if (!col.hidden) sum += col.width;
    }
    const gaps = term.width(out_sep) * (shown.items.len -| 1);
    if (width != null or term.size() != null) {
        // too wide: take it from the columns that may be cut, or whose long texts do not count
        for ([_]bool{ true, false }) |kind| for (shown.items) |i| {
            const col = &cols.items[i];
            if (sum + gaps <= total) break;
            if (!(if (kind) col.cut else col.loose)) continue;
            const less = @min(sum + gaps - total, col.width - @min(col.width, @max(col.min, 1)));
            col.width -= less;
            sum -= less;
        };
        if (full and total < std.math.maxInt(usize) and sum + gaps < total and shown.items.len > 0) {
            const extra = (total - sum - gaps) / shown.items.len;
            for (shown.items) |i| cols.items[i].width += extra;
        }
    }
    if (heading) {
        cells.items.len = 0;
        for (cols.items) |col| cells.push(col.name);
        printRow(cells.items, shown.items, out_sep);
    }
    while (rows.next()) |line| {
        split(line, seps, limit, &cells);
        printRow(cells.items, shown.items, out_sep);
    }
    return rc;
}

var texts: u.Vec(bulk.Text) = undefined;
var empty: enum { skip, bare, as_is } = .skip; // what becomes of lines without text
/// The lines of all files, from any place on.
const Items = struct {
    file: usize = 0,
    at: u64 = 0,
    lines: bulk.Lines = .{},
    open: bool = false,
    window: usize = 256 * 1024,

    /// Valid until the next call.
    fn next(self: *Items) ?[]const u8 {
        while (self.file < texts.items.len) {
            if (!self.open) {
                // what is in memory is shared, for the rest everyone has a window
                self.lines.text = texts.items[self.file];
                self.lines.text.window = self.window;
                self.open = true;
            }
            if (self.at >= self.lines.text.size) {
                if (self.lines.text.fd >= 0) self.lines.text.close();
                self.open = false;
                self.file += 1;
                self.at = 0;
                continue;
            }
            const s = self.lines.lineAt(self.at);
            self.at += s.len;
            const line = s[0 .. s.len - @intFromBool(s[s.len - 1] == '\n')];
            if (empty == .as_is or std.mem.indexOfNone(u8, line, " \t\r\x0b\x0c") != null) return line;
            if (empty == .bare) return "";
        }
        return null;
    }
};
fn bad(what: []const u8, value: []const u8) u8 {
    u.errf("column: {s}: '{s}'\n", .{ what, value });
    return 1;
}
fn split(line: []const u8, seps: ?[]const u8, limit: usize, cells: *u.Vec([]const u8)) void {
    cells.items.len = 0;
    const set = seps orelse " \t";
    var p: usize = 0;
    // without -s any run of blanks is one delimiter
    if (seps == null) while (p < line.len and std.mem.indexOfScalar(u8, set, line[p]) != null) {
        p += 1;
    };
    while (true) {
        if (seps == null and p >= line.len) return;
        const rest = limit > 0 and cells.items.len + 1 == limit;
        const e = if (rest) line.len else std.mem.indexOfAnyPos(u8, line, p, set) orelse line.len;
        cells.push(line[p..e]);
        if (e >= line.len) return;
        p = e + 1;
        if (seps == null) while (p < line.len and std.mem.indexOfScalar(u8, set, line[p]) != null) {
            p += 1;
        };
    }
}
fn printRow(row: []const []const u8, shown: []const usize, sep: []const u8) void {
    for (shown, 0..) |i, k| {
        const col = cols.items[i];
        const last = k + 1 == shown.len;
        var text = if (i < row.len) row[i] else "";
        if (k > 0) u.out(sep);
        if (col.cut) text = term.fit(text, col.width);
        const w = term.width(text);
        if (col.right) blanks(col.width -| w);
        u.out(text);
        if (!last and !col.right) {
            if (w > col.width) { // a long text of -E: go on in the next line
                u.out("\n");
                for (shown[0..k]) |j| {
                    blanks(cols.items[j].width);
                    blanks(term.width(sep));
                }
                blanks(col.width);
            } else blanks(col.width - w);
        }
    }
    u.out("\n");
}
fn blanks(n: usize) void {
    for (0..n) |_| u.out(" ");
}
fn jsonRow(o: *u.Vec(u8), row: []const []const u8, shown: []const usize) void {
    for (shown, 0..) |i, k| {
        o.pushSlice("         ");
        var key = u.Vec(u8).init(u.alloc);
        defer key.deinit();
        for (cols.items[i].name) |ch| key.push(std.ascii.toLower(ch));
        term.json(o, key.items);
        o.pushSlice(": ");
        if (i < row.len and row[i].len > 0) term.json(o, row[i]) else o.pushSlice("null");
        o.pushSlice(if (k + 1 < shown.len) ",\n" else "\n");
    }
    o.pushSlice("      }");
}
/// Without -t: every line is one item.
fn plainList(total: usize, rows_first: bool, spaces: usize) void {
    var all = Items{};
    var count: usize = 0;
    var each: usize = 0;
    while (all.next()) |s| {
        count += 1;
        each = @max(each, term.width(s));
    }
    if (count == 0) return;
    each = if (spaces > 0) each + spaces else (each + 8) & ~@as(usize, 7);
    all = .{};
    if (each >= total) {
        while (all.next()) |s| {
            u.out(s);
            u.out("\n");
        }
        return;
    }
    const across = @max(1, @min(count, total / each));
    const down = (count + across - 1) / across;
    // columns first: one reader for every column, each at its own place
    const readers = u.alloc.alloc(Items, if (rows_first) 1 else across) catch bulk.exhausted();
    @memset(readers, .{});
    if (!rows_first) for (0..count) |i| {
        if (i % down == 0) readers[i / down] = .{ .file = all.file, .at = all.at, .window = @max(4096, (4 << 20) / across) };
        _ = all.next();
    };
    for (0..down) |r| {
        var at: usize = 0;
        for (0..across) |k| {
            const i = if (rows_first) r * across + k else k * down + r;
            if (i >= count) break;
            const end = k * each;
            if (k > 0) {
                if (spaces > 0) blanks(end - at) else while ((at + 8) & ~@as(usize, 7) <= end) : (at = (at + 8) & ~@as(usize, 7)) u.out("\t");
                at = end;
            }
            const s = readers[if (rows_first) 0 else k].next() orelse break;
            u.out(s);
            at += term.width(s);
        }
        u.out("\n");
    }
}
