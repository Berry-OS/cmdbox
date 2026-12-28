// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// strings - the readable parts of a file; xxd - hex dump and back
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const input = @import("input.zig");
const linux = std.os.linux;

// ---------------------------------------------------------------- strings
pub fn strings(args_in: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "all", .key = 'a' },
        .{ .name = "data", .key = 'd' },
        .{ .name = "print-file-name", .key = 'f' },
        .{ .name = "bytes", .key = 'n', .arg = .req },
        .{ .name = "radix", .key = 't', .arg = .req },
        .{ .name = "include-all-whitespace", .key = 'w' },
        .{ .key = 'o' },
        .{ .name = "encoding", .key = 'e', .arg = .req },
        .{ .name = "output-separator", .key = 's', .arg = .req },
        .{ .name = "target", .key = 'T', .arg = .req },
        .{ .name = "unicode", .key = 'U', .arg = .req },
        .{ .name = "help", .key = 'h' },
        .{ .name = "version", .key = 'V' },
        .{ .key = 'v' },
    };
    // -8 is -n 8
    var args = u.Vec([]const u8).init(u.alloc);
    for (args_in) |a| {
        if (a.len > 1 and a[0] == '-' and std.ascii.isDigit(a[1])) {
            args.push("-n");
            args.push(a[1..]);
        } else args.push(a);
    }
    var p = g.Parser.init("strings", args.items, &opts);
    var s = Strings{};
    var names = false;
    while (p.next() catch return 1) |it| switch (it.key) {
        'f' => names = true,
        'n' => {
            s.min = std.fmt.parseInt(usize, it.val.?, 0) catch 0;
            if (s.min == 0) {
                u.errf("strings: invalid minimum string length {s}\n", .{it.val.?});
                return 1;
            }
        },
        't' => s.radix = switch (if (it.val.?.len == 1) it.val.?[0] else 0) {
            'o' => 8,
            'd' => 10,
            'x' => 16,
            else => {
                u.errf("strings: invalid radix {s}\n", .{it.val.?});
                return 1;
            },
        },
        'o' => s.radix = 8,
        'w' => s.spaces = true,
        'e' => {
            const k = if (it.val.?.len == 1) it.val.?[0] else 0;
            s.high = k == 'S';
            s.size = switch (k) {
                's', 'S' => 1,
                'b', 'l' => 2,
                'B', 'L' => 4,
                else => {
                    u.errf("strings: invalid encoding {s}\n", .{it.val.?});
                    return 1;
                },
            };
            s.little = k == 'l' or k == 'L';
        },
        's' => s.separator = it.val.?,
        'h' => {
            u.out("Usage: strings [OPTION]... [FILE]...\nPrint the sequences of printable characters in files (default: standard input).\n\n  -a, --all                     scan the whole file (always)\n  -f, --print-file-name         print the file name before each string\n  -n, --bytes=N, -N             at least N characters (4)\n  -t, --radix={o,d,x}           print the offset of the string\n  -o                            the same as -t o\n  -w, --include-all-whitespace  line ends and the like are part of a string\n  -e, --encoding={s,S,b,l,B,L}  7 bit, 8 bit, 16 bit big/little, 32 bit big/little endian\n  -s, --output-separator=TEXT   between the strings (line end)\n");
            return 0;
        },
        'V', 'v' => {
            u.out("strings (cmdbox)\n");
            return 0;
        },
        else => {},
    };
    const was = u.beginBuffer();
    defer u.endBuffer(was);
    var rc: u8 = 0;
    if (p.operands.items.len == 0) p.operands.push("-");
    for (p.operands.items) |file| {
        if (!u.same(file, "-") and u.isDir(file)) {
            u.errf("strings: Warning: '{s}' is a directory\n", .{file});
            rc = 1;
            continue;
        }
        var f = input.Reader.open(file, false, 0) orelse {
            rc = 1;
            continue;
        };
        defer f.close();
        s.scan(&f, if (!names) null else if (u.same(file, "-")) "{standard input}" else file);
        if (f.failed) rc = 1;
    }
    return rc;
}
const Strings = struct {
    min: usize = 4,
    radix: u8 = 0,
    spaces: bool = false,
    size: usize = 1,
    little: bool = false,
    high: bool = false,
    separator: []const u8 = "\n",

    fn at(self: *const Strings, d: []const u8, i: usize) ?u8 {
        if (i + self.size > d.len) return null;
        var v: u32 = 0;
        for (0..self.size) |k| v = v << 8 | d[i + if (self.little) self.size - 1 - k else k];
        const ok = v >= 32 and v < 127 or v == '\t' or self.high and v > 127 and v < 256 or self.spaces and v >= 9 and v <= 13;
        return if (ok) @intCast(v) else null;
    }
    fn scan(self: *const Strings, f: *input.Reader, name: ?[]const u8) void {
        var run = Found{ .s = self, .name = name, .held = .init(u.alloc) };
        defer run.held.deinit();
        while (true) {
            const d = f.buf[f.start..f.end];
            var i: usize = 0;
            while (i + self.size <= d.len) {
                if (self.at(d, i) == null) {
                    run.end();
                    i += 1;
                    // holes
                    while (i + 16 <= d.len and std.mem.readInt(u128, d[i..][0..16], .little) == 0) i += 12;
                    continue;
                }
                const from = i;
                while (self.at(d, i) != null) i += self.size;
                run.add(d[from..i], f.base + from);
            }
            f.start += i;
            f.base += i;
            if (!f.fill()) break;
        }
        run.end();
    }
};
/// A string as it is found, piece by piece: printed once it is long enough.
const Found = struct {
    s: *const Strings,
    name: ?[]const u8,
    held: u.Vec(u8),
    from: u64 = 0,
    printing: bool = false,

    fn add(self: *Found, part: []const u8, at: u64) void {
        const s = self.s;
        if (!self.printing) {
            if (self.held.items.len == 0) self.from = at;
            if ((self.held.items.len + part.len) / s.size < s.min) return self.held.pushSlice(part);
            self.printing = true;
            if (self.name) |n| {
                u.out(n);
                u.out(": ");
            }
            if (s.radix > 0) {
                var o = u.Vec(u8).init(u.alloc);
                defer o.deinit();
                u.putUint(&o, self.from, s.radix, 7, ' ');
                o.push(' ');
                u.out(o.items);
            }
            self.text(self.held.items);
        }
        self.text(part);
    }
    fn text(self: *Found, d: []const u8) void {
        var i: usize = 0;
        if (self.s.size == 1) u.out(d) else while (i < d.len) : (i += self.s.size) u.out(&.{self.s.at(d, i).?});
    }
    fn end(self: *Found) void {
        if (self.printing) u.out(self.s.separator);
        self.printing = false;
        self.held.items.len = 0;
    }
};

// ---------------------------------------------------------------- xxd
const Dump = struct {
    cols: usize = 16,
    group: usize = 2,
    bits: bool = false,
    little: bool = false,
    upper: bool = false,
    decimal: bool = false,
    skip_zeros: bool = false,
    base: u64 = 0,
    zeros: usize = 0,
    kept: []const u8 = "",
    line: u.Vec(u8),

    fn hex(self: *Dump, byte: u8) void {
        const digits = if (self.upper) "0123456789ABCDEF" else "0123456789abcdef";
        self.line.pushSlice(&.{ digits[byte >> 4], digits[byte & 15] });
    }
    fn row(self: *Dump, at: u64, d: []const u8) void {
        self.line.items.len = 0;
        const l = &self.line;
        u.putUint(l, self.base +% at, if (self.decimal) 10 else 16, 8, '0');
        l.pushSlice(": ");
        const digits: usize = if (self.bits) 8 else 2;
        const start = l.items.len;
        for (0..self.cols) |i| {
            if (i > 0 and i % self.group == 0) l.push(' ');
            // little endian: the bytes of a group in reverse
            const from = i - i % self.group;
            const k = if (self.little) from + self.group - 1 - i % self.group else i;
            if (k >= d.len) {
                if (self.little and from < d.len) l.pushN(' ', digits);
                if (!self.little or from >= d.len) break;
            } else if (self.bits) u.putUint(l, d[k], 2, 8, '0') else self.hex(d[k]);
        }
        const width = ((digits * self.group + 1) * self.cols - 1) / self.group;
        l.pushN(' ', width + 2 - (l.items.len - start));
        for (d) |ch| l.push(if (ch >= 32 and ch < 127) ch else '.');
        l.push('\n');
        const zero = std.mem.allEqual(u8, d, 0);
        self.print(if (!self.skip_zeros or !zero) 1 else 0);
    }
    /// 1: print, 0: a row of zeros that may be left out, -1: the end
    fn print(self: *Dump, kind: i32) void {
        if (kind == 0 and self.zeros == 1) self.kept = u.alloc.dupe(u8, self.line.items) catch "";
        if (kind != 0) {
            if (kind < 0) self.zeros -|= 1;
            if (self.zeros == 2) u.out(self.kept);
            if (self.zeros > 2) u.out("*\n");
            if (kind > 0 or self.zeros > 0) u.out(self.line.items);
            self.zeros = 0;
        } else {
            if (self.zeros == 0) u.out(self.line.items);
            self.zeros += 1;
        }
    }
};
const xxd_usage =
    \\Usage: xxd [options] [infile [outfile]]
    \\       xxd -r [-s offset] [-c cols] [-p] [infile [outfile]]
    \\Make a hex dump, or turn one back into bytes.
    \\
    \\  -a           a "*" for rows of zeros
    \\  -b           bits
    \\  -C           upper case names with -i
    \\  -c cols      bytes in a row (16; -i 12, -p 30, -b 6)
    \\  -d           offsets in decimal
    \\  -e           little endian groups
    \\  -g bytes     bytes in a group (2; -e 4, -b 1)
    \\  -i           output as a C array
    \\  -l len       stop after len bytes
    \\  -n name      name of the array
    \\  -o off       add off to the printed offset
    \\  -p           plain hex digits
    \\  -r           from hex to bytes
    \\  -s [+][-]n   start at n (from the end with -)
    \\  -u           upper case hex digits
    \\
;
fn number(s: []const u8) ?i64 {
    const plus = std.mem.startsWith(u8, s, "+");
    return std.fmt.parseInt(i64, if (plus) s[1..] else s, 0) catch null;
}
fn failed(comptime fmt: []const u8, args: anytype, rc: u8) u8 {
    u.errf("xxd: " ++ fmt ++ "\n", args);
    return rc;
}
pub fn xxd(args: []const []const u8) u8 {
    var d = Dump{ .line = u.Vec(u8).init(u.alloc) };
    var cols: ?usize = null;
    var group: ?usize = null;
    var kind: enum { dump, plain, c } = .dump;
    var back = false;
    var caps = false;
    var len: ?u64 = null;
    var start: i64 = 0;
    var var_name: ?[]const u8 = null;
    var files = u.Vec([]const u8).init(u.alloc);
    var i: usize = 0;
    var ended = false;
    while (i < args.len) : (i += 1) {
        var a = args[i];
        if (ended or a.len < 2 or a[0] != '-') {
            files.push(a);
            continue;
        }
        if (u.same(a, "--")) {
            ended = true;
            continue;
        }
        if (a[1] == '-') a = a[1..];
        if (u.same(a, "-ps") or u.same(a, "-postscript") or u.same(a, "-plain")) a = "-p";
        if (u.same(a, "-help")) a = "-h";
        for ([_][]const u8{ "-cols", "-groupsize", "-len", "-seek", "-skip", "-name", "-offset", "-autoskip", "-bits", "-capitalize", "-include", "-revert", "-uppercase", "-version", "-decimal" }) |name| if (u.same(a, name)) {
            a = if (u.same(name, "-capitalize")) "-C" else name[0..2];
        };
        var k: usize = 1;
        while (k < a.len) : (k += 1) switch (a[k]) {
            'a' => d.skip_zeros = true,
            'b' => d.bits = true,
            'C' => caps = true,
            'd' => d.decimal = true,
            'e' => d.little = true,
            'E' => {},
            'i' => kind = .c,
            'p' => kind = .plain,
            'r' => back = true,
            'u' => d.upper = true,
            'v' => {
                u.out("xxd (cmdbox)\n");
                return 0;
            },
            'h' => {
                u.out(xxd_usage);
                return 0;
            },
            'c', 'g', 'l', 'n', 'o', 's', 'R' => {
                const v = if (k + 1 < a.len) a[k + 1 ..] else n: {
                    i += 1;
                    if (i >= args.len) {
                        u.err(xxd_usage);
                        return 1;
                    }
                    break :n args[i];
                };
                if (a[k] == 'n') var_name = v else if (a[k] != 'R') {
                    const n = number(v) orelse return failed("invalid number '{s}'", .{v}, 1);
                    if (n < 0 and a[k] != 's' and a[k] != 'o') return failed("invalid number '{s}'", .{v}, 1);
                    switch (a[k]) {
                        'c' => cols = @intCast(n),
                        'g' => group = @intCast(n),
                        'l' => len = @intCast(n),
                        'o' => d.base = @bitCast(n),
                        else => start = n,
                    }
                }
                break;
            },
            else => {
                u.err(xxd_usage);
                return 1;
            },
        };
    }
    if (files.items.len > 2) {
        u.err(xxd_usage);
        return 1;
    }
    const name = if (files.items.len > 0) files.items[0] else "-";
    const from_stdin = u.same(name, "-");
    var fd: i32 = 0;
    if (!from_stdin) {
        const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0);
        if (!u.ok(rc)) return failed("{s}: {s}", .{ name, u.strerr(u.errno(rc)) }, 2);
        fd = @intCast(rc);
    }
    if (files.items.len > 1 and !u.same(files.items[1], "-")) {
        const f = u.File.open(files.items[1], .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = !back }, 0o666) orelse return failed("{s}: cannot create", .{files.items[1]}, 3);
        _ = linux.dup2(f.fd, 1);
    }
    const was = u.beginBuffer();
    defer u.endBuffer(was);
    if (back) {
        var f = input.Reader{ .fd = fd, .owned = false, .name = name, .silent = false, .delim = '\n', .buf = u.alloc.alloc(u8, input.Reader.initial) catch return 1 };
        const rc = if (kind == .plain) plainBack(&f) else dumpBack(&f, start);
        return if (f.failed) 2 else rc;
    }
    // seek; what cannot seek is read and thrown away
    var at: u64 = 0;
    if (start != 0) {
        if (start < 0) {
            at = u.seek(fd, start, 2) orelse return failed("Sorry, cannot seek.", .{}, 4);
        } else if (u.seek(fd, start, 0)) |x| at = x else {
            var trash: [4096]u8 = undefined;
            while (at < start) {
                const n = (u.File{ .fd = fd }).read(trash[0..@min(trash.len, @as(u64, @intCast(start)) - at)]);
                if (n == 0) return failed("Sorry, cannot seek.", .{}, 4);
                at += n;
            }
        }
    }
    d.cols = cols orelse switch (kind) {
        .plain => 30,
        .c => 12,
        .dump => if (d.bits) 6 else 16,
    };
    if (d.cols == 0 and kind != .plain) d.cols = switch (kind) {
        .c => 12,
        else => if (d.bits) 6 else 16,
    };
    if (d.cols > 256 and kind == .dump) return failed("invalid number of columns (max. 256).", .{}, 1);
    d.group = group orelse if (d.bits) 1 else if (d.little) 4 else 2;
    if (d.group == 0 or d.group > d.cols) d.group = if (d.little) 4 else @max(1, d.cols);
    if (d.little and @popCount(d.group) != 1) return failed("number of octets per group must be a power of 2 with -e.", .{}, 1);
    var total: u64 = 0;
    const row_len = if (d.cols == 0) 4096 else d.cols;
    var buf = u.alloc.alloc(u8, row_len) catch return 1;
    var full = true;
    var ident = u.Vec(u8).init(u.alloc);
    if (kind == .c and (!from_stdin or var_name != null)) {
        const base = var_name orelse name;
        if (base.len > 0 and std.ascii.isDigit(base[0])) ident.pushSlice("__");
        for (base) |ch| ident.push(if (!std.ascii.isAlphanumeric(ch)) '_' else if (caps) std.ascii.toUpper(ch) else ch);
        u.outf("unsigned char {s}[] = {{\n", .{ident.items});
    }
    var reader = Buffered{ .fd = fd };
    while (true) {
        const want: usize = if (len) |n| @intCast(@min(row_len, n - total)) else row_len;
        const n = reader.read(buf[0..want]);
        if (n == 0) break;
        const part = buf[0..n];
        switch (kind) {
            .dump => d.row(at, part),
            .plain => {
                d.line.items.len = 0;
                for (part) |ch| d.hex(ch);
                if (d.cols > 0) d.line.push('\n');
                u.out(d.line.items);
            },
            .c => {
                d.line.items.len = 0;
                for (part, 0..) |ch, j| {
                    if (total + j > 0) d.line.push(',');
                    d.line.pushSlice(if (j == 0) (if (total > 0) "\n  " else "  ") else " ");
                    d.line.pushSlice(if (d.upper) "0X" else "0x");
                    d.hex(ch);
                }
                u.out(d.line.items);
            },
        }
        at += n;
        total += n;
        full = n == row_len;
        if (n < want) break;
    }
    if (kind == .plain and d.cols == 0 and total > 0) u.out("\n");
    if (kind == .c) {
        if (total > 0) u.out("\n");
        if (ident.items.len > 0) u.outf("}};\nunsigned int {s}_{s} = {d};\n", .{ ident.items, if (caps) "LEN" else "len", total });
    }
    if (kind == .dump and d.skip_zeros) d.print(-1);
    return 0;
}
const Buffered = struct {
    fd: i32,
    buf: [32768]u8 = undefined,
    pos: usize = 0,
    end: usize = 0,
    fn read(self: *Buffered, dst: []u8) usize {
        var n: usize = 0;
        while (n < dst.len) {
            if (self.pos == self.end) {
                self.pos = 0;
                self.end = (u.File{ .fd = self.fd }).read(&self.buf);
                if (self.end == 0) break;
            }
            const k = @min(dst.len - n, self.end - self.pos);
            @memcpy(dst[n..][0..k], self.buf[self.pos..][0..k]);
            self.pos += k;
            n += k;
        }
        return n;
    }
};
fn digit(ch: u8) ?u8 {
    return std.fmt.charToDigit(ch, 16) catch null;
}
fn plainBack(f: *input.Reader) u8 {
    var high: ?u8 = null;
    while (f.fill()) : (f.start = f.end) for (f.buf[f.start..f.end]) |ch| {
        const v = digit(ch) orelse {
            // a line that ends in the middle of a byte goes on in the next one
            if (std.mem.indexOfScalar(u8, " \t\r\n", ch) == null) high = null;
            continue;
        };
        if (high) |h| {
            u.out(&.{h << 4 | v});
            high = null;
        } else high = v;
    };
    return 0;
}
fn dumpBack(f: *input.Reader, base: i64) u8 {
    var at: i64 = 0; // where the output is
    while (f.next()) |rec| {
        const line = rec.text;
        var p: usize = 0;
        while (p < line.len and line[p] == ' ') p += 1;
        var off: i64 = 0;
        const first = p;
        while (p < line.len and digit(line[p]) != null) : (p += 1) off = off *% 16 +% digit(line[p]).?;
        if (p == first or p >= line.len or line[p] != ':') continue;
        p += 1;
        off +%= base;
        if (off != at) {
            u.flush();
            if (u.seek(1, off, 0) != null) at = off else {
                if (off < at) return failed("Sorry, cannot seek backwards.", .{}, 5);
                while (at < off) : (at += 1) u.out(&.{0});
            }
        }
        // pairs of digits; two blanks in a row end the hex part
        while (p < line.len) {
            if (line[p] == ' ') {
                if (p + 1 < line.len and line[p + 1] == ' ') break;
                p += 1;
                continue;
            }
            const h = digit(line[p]) orelse break;
            const l = if (p + 1 < line.len) digit(line[p + 1]) orelse break else break;
            u.out(&.{h << 4 | l});
            at += 1;
            p += 2;
        }
    }
    return 0;
}
