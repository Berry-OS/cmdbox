// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// cmp - compare two files byte by byte
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const outf = u.outf;
const errf = u.errf;

pub fn run(args: []const []const u8) u8 {
    var files = u.Vec([]const u8).init(u.alloc);
    var silent = false;
    var options = true;
    for (args) |arg| {
        if (options and std.mem.eql(u8, arg, "--")) {
            options = false;
            continue;
        }
        if (options and (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--silent") or std.mem.eql(u8, arg, "--quiet"))) {
            silent = true;
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            errf("cmp: unsupported option: {s}\n", .{arg});
            return 2;
        }
        files.push(arg);
    }
    if (files.items.len < 1 or files.items.len > 2) {
        errf("cmp: file1 [file2] required\n", .{});
        return 2;
    }
    if (files.items.len == 1) files.push("-");
    const n1 = files.items[0];
    const n2 = files.items[1];
    const f1 = compareFile(n1) orelse return 2;
    defer if (f1.fd != 0) f1.close();
    const f2 = compareFile(n2) orelse return 2;
    defer if (f2.fd != 0) f2.close();
    var b1: [4096]u8 = undefined;
    var b2: [4096]u8 = undefined;
    var byte_no: u64 = 0;
    var line_no: u64 = 1;
    while (true) {
        const size1 = compareRead(f1, &b1) orelse return 2;
        const size2 = compareRead(f2, &b2) orelse return 2;
        for (0..@min(size1, size2)) |k| {
            byte_no += 1;
            if (b1[k] != b2[k]) {
                if (!silent) outf("{s} {s} differ: byte {d}, line {d}\n", .{ n1, n2, byte_no, line_no });
                return 1;
            }
            if (b1[k] == '\n') line_no += 1;
        }
        if (size1 != size2) {
            if (!silent) errf("cmp: EOF on {s} after byte {d}, line {d}\n", .{ if (size1 < size2) n1 else n2, byte_no, line_no });
            return 1;
        }
        if (size1 == 0) return 0;
    }
}

fn compareFile(name: []const u8) ?u.File {
    if (std.mem.eql(u8, name, "-")) return u.File{ .fd = 0 };
    return u.File.open(name, .{ .ACCMODE = .RDONLY }, 0) orelse {
        errf("cmp: {s}: {s}\n", .{ name, u.strerr(u.errno(linux.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0))) });
        return null;
    };
}

fn compareRead(file: u.File, buffer: []u8) ?usize {
    var used: usize = 0;
    while (used < buffer.len) {
        const rc = linux.read(file.fd, buffer.ptr + used, buffer.len - used);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) {
            errf("compare: read error\n", .{});
            return null;
        }
        if (rc == 0) break;
        used += rc;
    }
    return used;
}
