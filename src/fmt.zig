// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Formatted output like std.fmt, which compiles code of its own for every format
// string. Here a call only passes a short program and its arguments to one function;
// with some two thousand calls that makes the binary much smaller. Formats that are
// not covered ({any}, {f}, {?}, integers of more than 64 bits) still go to std.fmt.
const std = @import("std");
const Writer = std.Io.Writer;
const Alignment = std.fmt.Alignment;

// A program is text, with instructions in between: 0 ends it, 1 stands for the
// character that follows (0...31 and 128...255 in the text of a format are rare),
// 0x80 | kind prints an argument.
const more = 0x40; // three bytes follow: fill, flags and alignment, width, precision
const Kind = enum(u6) { str, zstr, char, unsigned, signed, wide_unsigned, wide_signed, float, hex, HEX, octal, wide_hex, wide_HEX, wide_octal, binary, wide_binary, scientific };
const Flags = packed struct(u8) { alignment: u2, width: bool, precision: bool, width_arg: bool, precision_arg: bool, _: u2 = 0 };

fn escaped(c: u8) bool {
    return c < 2 or c >= 0x80;
}
/// The kind for a value, null if std.fmt has to do it.
fn kindOf(comptime T: type, comptime spec: []const u8) ?Kind {
    const info = @typeInfo(T);
    if (spec.len == 0) return switch (info) {
        .int, .comptime_int => kindOf(T, "d"),
        .bool => .str,
        else => null,
    };
    if (spec.len != 1) return null;
    const c = spec[0];
    switch (info) {
        .pointer => |p| if (c == 's') return switch (p.size) {
            .slice => if (p.child == u8) .str else null,
            .one => if (@typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8) .str else null,
            .many, .c => if (p.child == u8) .zstr else null,
        },
        .@"enum" => {
            if (c == 't') return .str;
            return kindOf(info.@"enum".tag_type, spec);
        },
        .error_set => return if (c == 't') .str else null,
        .int => |i| {
            if (c == 'c') return if (T == u8) .char else null;
            if (i.bits > 64) return null;
            const wide = i.bits > @bitSizeOf(usize);
            const neg = i.signedness == .signed;
            return switch (c) {
                'd' => if (neg) (if (wide) .wide_signed else .signed) else if (wide) .wide_unsigned else .unsigned,
                'x' => if (neg) null else if (wide) .wide_hex else .hex,
                'X' => if (neg) null else if (wide) .wide_HEX else .HEX,
                'o' => if (neg) null else if (wide) .wide_octal else .octal,
                'b' => if (neg) null else if (wide) .wide_binary else .binary,
                else => null,
            };
        },
        .comptime_int => return switch (c) {
            'd' => .wide_signed,
            'c' => .char,
            else => null,
        },
        .float => if (T == f64) return switch (c) {
            'd' => .float,
            'e' => .scientific,
            else => null,
        },
        .comptime_float => if (c == 'd') return .float,
        else => {},
    }
    return null;
}
fn words(comptime k: Kind) usize {
    return switch (k) {
        .str => 2,
        .wide_unsigned, .wide_signed, .wide_hex, .wide_HEX, .wide_octal, .wide_binary, .float, .scientific => 8 / @sizeOf(usize),
        else => 1,
    };
}
const Program = struct {
    code: [:0]const u8,
    /// Field of the arguments and what to pass of it, in order.
    args: []const Item,
    size: usize,
    const Item = struct { field: usize, kind: Kind };
};
fn compile(comptime format: []const u8, comptime Args: type) ?Program {
    @setEvalBranchQuota(format.len * 1000 + 10000);
    const fields = @typeInfo(Args).@"struct".fields;
    var code: []const u8 = "";
    var items: []const Program.Item = &.{};
    var size: usize = 0;
    var state = std.fmt.ArgState{ .args_len = fields.len };
    var i: usize = 0;
    while (i < format.len) {
        const c = format[i];
        i += 1;
        if (c == '{' or c == '}') {
            if (i < format.len and format[i] == c) {
                code = code ++ &[1]u8{c};
                i += 1;
                continue;
            }
            if (c == '}') return null;
            const from = i;
            while (i < format.len and format[i] != '}') i += 1;
            if (i == format.len) return null;
            const p = std.fmt.Placeholder.parse(format[from..i]);
            i += 1;
            var flags = Flags{ .alignment = @intFromEnum(p.alignment), .width = p.width != .none, .precision = p.precision != .none, .width_arg = p.width == .named, .precision_arg = p.precision == .named };
            var numbers = [2]u8{ 0, 0 };
            for (.{ p.width, p.precision }, 0..) |s, k| switch (s) {
                .none => {},
                .number => |n| {
                    if (n > 255) return null;
                    numbers[k] = n;
                },
                .named => |name| {
                    const f = std.meta.fieldIndex(Args, name) orelse return null;
                    _ = state.nextArg(f) orelse return null;
                    if (@typeInfo(fields[f].type) != .int and @typeInfo(fields[f].type) != .comptime_int) return null;
                    items = items ++ &[1]Program.Item{.{ .field = f, .kind = .unsigned }};
                    size += 1;
                },
            };
            const pos: ?usize = switch (p.arg) {
                .none => null,
                .number => |n| n,
                .named => |name| std.meta.fieldIndex(Args, name) orelse return null,
            };
            const f = state.nextArg(pos) orelse return null;
            var kind = kindOf(fields[f].type, p.specifier_arg) orelse return null;
            if (kind == .wide_signed and fields[f].type == comptime_int and fields[f].defaultValue().? >= 0) kind = .wide_unsigned;
            items = items ++ &[1]Program.Item{.{ .field = f, .kind = kind }};
            size += words(kind);
            if (flags.width or flags.precision) {
                if (flags.precision and kind != .float and kind != .scientific) flags.precision = false;
                code = code ++ &[_]u8{ 0x80 | more | @as(u8, @intFromEnum(kind)), p.fill, @bitCast(flags), numbers[0], numbers[1] };
            } else code = code ++ &[1]u8{0x80 | @as(u8, @intFromEnum(kind))};
            continue;
        }
        if (escaped(c)) code = code ++ &[1]u8{1};
        code = code ++ &[1]u8{c};
    }
    if (state.hasUnusedArgs()) return null;
    const whole = code[0..code.len].* ++ [1]u8{0};
    return .{ .code = whole[0..code.len :0], .args = items, .size = size };
}
inline fn string(v: anytype) []const u8 {
    return switch (@typeInfo(@TypeOf(v))) {
        .bool => if (v) "true" else "false",
        .@"enum" => @tagName(v),
        .error_set => @errorName(v),
        else => v,
    };
}
/// The arguments as words, in the order of the program.
inline fn collect(comptime p: Program, args: anytype) [p.size]usize {
    var w: [p.size]usize = undefined;
    comptime var n = 0;
    inline for (p.args) |item| {
        const fields = @typeInfo(@TypeOf(args)).@"struct".fields;
        const v = @field(args, fields[item.field].name);
        const V = @TypeOf(v);
        const number = if (@typeInfo(V) == .@"enum") blk: {
            break :blk if (item.kind == .str) 0 else @intFromEnum(v);
        } else v;
        switch (item.kind) {
            .str => {
                const s = string(v);
                w[n] = @intFromPtr(s.ptr);
                w[n + 1] = s.len;
            },
            .zstr => w[n] = @intFromPtr(@as([*]const u8, @ptrCast(v))),
            .char, .unsigned, .hex, .HEX, .octal, .binary => w[n] = @intCast(number),
            .signed => w[n] = @bitCast(@as(isize, number)),
            else => {
                const x: u64 = switch (item.kind) {
                    .wide_signed => @bitCast(@as(i64, number)),
                    .float, .scientific => @bitCast(@as(f64, number)),
                    else => number,
                };
                if (@sizeOf(usize) == 8) w[n] = x else {
                    w[n] = @truncate(x);
                    w[n + 1] = @truncate(x >> 32);
                }
            },
        }
        n += comptime words(item.kind);
    }
    return w;
}

fn run(w: *Writer, program: [*:0]const u8, args: [*]const usize) Writer.Error!void {
    var p = program;
    var a = args;
    while (true) {
        var n: usize = 0;
        while (p[n] > 1 and p[n] < 0x80) n += 1;
        if (n > 0) try w.writeAll(p[0..n]);
        p += n;
        const op = p[0];
        p += 1;
        if (op == 0) return;
        if (op == 1) {
            try w.writeByte(p[0]);
            p += 1;
            continue;
        }
        var fill: u8 = ' ';
        var alignment = Alignment.right;
        var width: usize = 0;
        var precision: ?usize = null;
        if (op & more != 0) {
            const flags: Flags = @bitCast(p[1]);
            fill = p[0];
            alignment = @enumFromInt(flags.alignment);
            width = p[2];
            if (flags.precision) precision = p[3];
            p += 4;
            if (flags.width_arg) {
                width = a[0];
                a += 1;
            }
            if (flags.precision_arg) {
                precision = a[0];
                a += 1;
            }
        }
        const kind: Kind = @enumFromInt(op & 0x3f);
        var buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
        var s: []const u8 = undefined;
        switch (kind) {
            .str => {
                s = @as([*]const u8, @ptrFromInt(a[0] | @intFromBool(a[1] == 0)))[0..a[1]];
                a += 2;
            },
            .zstr => {
                s = std.mem.span(@as([*:0]const u8, @ptrFromInt(a[0])));
                a += 1;
            },
            .char => {
                buf[0] = @truncate(a[0]);
                s = buf[0..1];
                a += 1;
            },
            else => {
                const wide = switch (kind) {
                    .wide_unsigned, .wide_signed, .wide_hex, .wide_HEX, .wide_octal, .wide_binary, .float, .scientific => true,
                    else => false,
                };
                var v: u64 = a[0];
                a += 1;
                if (@sizeOf(usize) < 8) {
                    if (wide) {
                        v |= @as(u64, a[0]) << 32;
                        a += 1;
                    } else if (kind == .signed) v = @bitCast(@as(i64, @as(isize, @bitCast(@as(usize, @truncate(v))))));
                }
                if (kind == .float or kind == .scientific) {
                    s = std.fmt.float.render(&buf, @as(f64, @bitCast(v)), .{ .mode = if (kind == .float) .decimal else .scientific, .precision = precision }) catch "(float)";
                } else {
                    const signed = kind == .signed or kind == .wide_signed;
                    const neg = signed and v >> 63 != 0;
                    if (neg) v = 0 -% v;
                    var i: usize = 72;
                    const shift: u6 = switch (kind) {
                        .hex, .HEX, .wide_hex, .wide_HEX => 4,
                        .octal, .wide_octal => 3,
                        .binary, .wide_binary => 1,
                        else => 0,
                    };
                    const digits = if (kind == .HEX or kind == .wide_HEX) "0123456789ABCDEF" else "0123456789abcdef";
                    while (true) {
                        i -= 1;
                        if (shift != 0) {
                            buf[i] = digits[@intCast(v & (@as(u64, 1) << shift) - 1)];
                            v >>= shift;
                        } else if (v >> 32 != 0) {
                            buf[i] = '0' + @as(u8, @intCast(v % 10));
                            v /= 10;
                        } else { // a small build does not turn a division by a constant into this
                            const q = v * 0xCCCCCCCD >> 35;
                            buf[i] = '0' + @as(u8, @intCast(v - q * 10));
                            v = q;
                        }
                        if (v == 0) break;
                    }
                    if (neg or signed and width != 0) {
                        i -= 1;
                        buf[i] = if (neg) '-' else '+';
                    }
                    s = buf[i..72];
                }
            },
        }
        if (width <= s.len) try w.writeAll(s) else try w.alignBuffer(s, width, alignment, fill);
    }
}

pub inline fn print(w: *Writer, comptime format: []const u8, args: anytype) Writer.Error!void {
    if (comptime compile(format, @TypeOf(args))) |p| {
        const list = collect(p, args);
        return run(w, p.code, &list);
    }
    return w.print(format, args);
}
fn runBuf(buf: []u8, code: [*:0]const u8, args: [*]const usize) error{NoSpaceLeft}![]u8 {
    var w: Writer = .fixed(buf);
    run(&w, code, args) catch return error.NoSpaceLeft;
    return w.buffered();
}
pub inline fn bufPrint(buf: []u8, comptime format: []const u8, args: anytype) error{NoSpaceLeft}![]u8 {
    if (comptime compile(format, @TypeOf(args))) |p| {
        const list = collect(p, args);
        return runBuf(buf, p.code, &list);
    }
    return std.fmt.bufPrint(buf, format, args);
}
fn runAlloc(a: std.mem.Allocator, code: [*:0]const u8, args: [*]const usize) error{OutOfMemory}![]u8 {
    var w = Writer.Allocating.init(a);
    defer w.deinit();
    run(&w.writer, code, args) catch return error.OutOfMemory;
    return w.toOwnedSlice();
}
pub inline fn allocPrint(a: std.mem.Allocator, comptime format: []const u8, args: anytype) error{OutOfMemory}![]u8 {
    if (comptime compile(format, @TypeOf(args))) |p| {
        const list = collect(p, args);
        return runAlloc(a, p.code, &list);
    }
    return std.fmt.allocPrint(a, format, args);
}
fn runText(code: [*:0]const u8, args: [*]const usize, use: *const fn ([]const u8) void) void {
    var b: [2048]u8 = undefined;
    if (runBuf(&b, code, args)) |s| return use(s) else |_| {}
    const a = std.heap.c_allocator;
    const long = runAlloc(a, code, args) catch return;
    defer a.free(long);
    use(long);
}
/// Pass the text to a function.
pub inline fn withText(comptime format: []const u8, args: anytype, use: *const fn ([]const u8) void) void {
    if (comptime compile(format, @TypeOf(args))) |p| {
        const list = collect(p, args);
        return runText(p.code, &list, use);
    }
    const a = std.heap.c_allocator;
    const long = std.fmt.allocPrint(a, format, args) catch return;
    defer a.free(long);
    use(long);
}

test "the same text as std.fmt" {
    const E = enum { one, two };
    const t = std.testing;
    var b1: [600]u8 = undefined;
    var b2: [600]u8 = undefined;
    const z: [*:0]const u8 = "zero";
    const s: []const u8 = "text";
    inline for (.{ @as(u8, 7), @as(u8, 255), @as(i8, -128), @as(i32, -5), @as(i32, 42), @as(u16, 65535), @as(i64, std.math.minInt(i64)), @as(u64, std.math.maxInt(u64)), @as(usize, 0), @as(u32, 1000000000), @as(i64, 4294967296), @as(u3, 5), 17 }) |v| {
        inline for (.{ "{d}", "{}", "{d:5}", "{d:0>3}", "{d: >12}|{0d: <12}|{0d:^12}", "x{d:08}", "{{{d}}}" }) |f| try t.expectEqualStrings(try std.fmt.bufPrint(&b1, f, .{v}), try bufPrint(&b2, f, .{v}));
        if (v >= 0) inline for (.{ "{x}", "{X:0>4}", "{o:0>3}", "{b:0>8}", "{x:0>2}é\x01" }) |f| try t.expectEqualStrings(try std.fmt.bufPrint(&b1, f, .{v}), try bufPrint(&b2, f, .{v}));
    }
    inline for (.{ 0.0, 1.5, -2.25, 1e300, 1e-7, 123456.789, std.math.inf(f64), std.math.nan(f64) }) |x| {
        const v: f64 = x;
        inline for (.{ "{d}", "{d:.0}", "{d:.2}", "{d: >9.1}", "{d: <12.3}|", "{e}", "{e:.3}" }) |f| try t.expectEqualStrings(try std.fmt.bufPrint(&b1, f, .{v}), try bufPrint(&b2, f, .{v}));
    }
    const n: usize = 9;
    inline for (.{
        .{ "{s} {s} {s}", .{ s, z, "lit" } },
        .{ "{s: <8}|{s: >8}|{s:_^9}|", .{ s, z, "é" } },
        .{ "{s:>3}{c}{c:>3}", .{ s, @as(u8, 'x'), @as(u8, 200) } },
        .{ "{t} {} {d} {t}", .{ E.two, true, E.two, error.Bad } },
        .{ "{[s]s: <[w]}|{[v]d:.[p]}|", .{ .s = s, .w = n, .v = @as(f64, 1.0 / 3.0), .p = n - 5 } },
        .{ "{[a]s}{[b]d}{[a]s}", .{ .a = s, .b = n } },
        .{ "{1s}{0d}", .{ n, s } },
        .{ "", .{} },
        .{ "{any}", .{@as(?u8, 3)} },
        .{ "{d}", .{@as(u128, 1) << 100} },
    }) |c| {
        const want = try std.fmt.bufPrint(&b1, c[0], c[1]);
        try t.expectEqualStrings(want, try bufPrint(&b2, c[0], c[1]));
        const got = try allocPrint(t.allocator, c[0], c[1]);
        defer t.allocator.free(got);
        try t.expectEqualStrings(want, got);
    }
    try t.expectError(error.NoSpaceLeft, bufPrint(b2[0..3], "{s}", .{s}));
}
