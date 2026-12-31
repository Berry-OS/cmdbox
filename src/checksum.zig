// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
const std = @import("std");
const u = @import("util.zig");
const linux = std.os.linux;
const input = @import("input.zig");
const same = u.same;
pub fn md5(args: []const []const u8) u8 {
    return run(std.crypto.hash.Md5, "MD5", args);
}
pub fn sha1(args: []const []const u8) u8 {
    return run(@import("shani.zig").Sha1, "SHA1", args);
}
pub fn sha256(args: []const []const u8) u8 {
    return run(@import("shani.zig").Sha256, "SHA256", args);
}
pub fn sha224(args: []const []const u8) u8 {
    return run(std.crypto.hash.sha2.Sha224, "SHA224", args);
}
pub fn sha384(args: []const []const u8) u8 {
    return run(std.crypto.hash.sha2.Sha384, "SHA384", args);
}
pub fn sha512(args: []const []const u8) u8 {
    return run(std.crypto.hash.sha2.Sha512, "SHA512", args);
}
const Blake = std.crypto.hash.blake2.Blake2b512;
pub fn b2(args: []const []const u8) u8 {
    return run(Blake, "BLAKE2b", args);
}
var hex_buf: [128]u8 = undefined;
/// The first `length` bytes of the digest in hex; only b2sum has a length of its own.
fn digest(comptime Hash: type, name: []const u8, length: usize, silent: bool) ?[]const u8 {
    const file = if (same(name, "-")) u.File{ .fd = 0 } else u.File.open(name, .{ .ACCMODE = .RDONLY }, 0) orelse {
        if (!silent) u.errf("{s}: {s}: {s}\n", .{ u.applet_name, name, u.strerr(u.errno(u.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0))) });
        return null;
    };
    defer if (file.fd != 0) file.close();
    var state = Hash.init(if (Hash == Blake) .{ .expected_out_bits = length * 8 } else .{});
    var buffer: [32768]u8 = undefined;
    while (true) {
        const rc = linux.read(file.fd, &buffer, buffer.len);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) return null;
        if (rc == 0) break;
        state.update(buffer[0..rc]);
    }
    var bytes: [Hash.digest_length]u8 = undefined;
    state.final(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    @memcpy(hex_buf[0..hex.len], &hex);
    return hex_buf[0 .. length * 2];
}
fn escaped(name: []const u8) bool {
    return std.mem.indexOfAny(u8, name, "\\\n\r") != null;
}
fn printName(name: []const u8) void {
    for (name) |byte| switch (byte) {
        '\\' => u.out("\\\\"),
        '\n' => u.out("\\n"),
        '\r' => u.out("\\r"),
        else => u.out(&.{byte}),
    };
}
fn unescape(text: []const u8) ?[]const u8 {
    var result = u.Vec(u8).init(u.alloc);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            if (i == text.len) return null;
            result.push(switch (text[i]) {
                '\\' => '\\',
                'n' => '\n',
                'r' => '\r',
                else => return null,
            });
        } else result.push(text[i]);
    }
    return result.items;
}
fn run(comptime Hash: type, comptime label: []const u8, args: []const []const u8) u8 {
    var zero = false;
    var check = false;
    var binary = false;
    var tag = false;
    var quiet = false;
    var status = false;
    var strict = false;
    var ignore_missing = false;
    var files = u.Vec([]const u8).init(u.alloc);
    var options = true;
    var length: usize = Hash.digest_length;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (Hash == Blake and options and (std.mem.startsWith(u8, arg, "-l") or std.mem.startsWith(u8, arg, "--length"))) {
            const attached = if (arg[1] == 'l') arg[2..] else if (arg.len > 9 and arg[8] == '=') arg[9..] else arg[8..];
            if (attached.len == 0) i += 1;
            const value = if (attached.len > 0) attached else if (i < args.len) args[i] else return bad();
            const bits = std.fmt.parseInt(usize, value, 10) catch return badLength(value);
            if (bits % 8 != 0 or bits > 512) return badLength(value);
            length = if (bits == 0) 64 else bits / 8;
            continue;
        }
        if (options and same(arg, "--")) {
            options = false;
            continue;
        }
        if (options and same(arg, "--zero")) {
            zero = true;
            continue;
        }
        if (options and same(arg, "--check")) {
            check = true;
            continue;
        }
        if (options and same(arg, "--binary")) {
            binary = true;
            continue;
        }
        if (options and same(arg, "--text")) {
            binary = false;
            continue;
        }
        if (options and same(arg, "--tag")) {
            tag = true;
            continue;
        }
        if (options and same(arg, "--quiet")) {
            quiet = true;
            continue;
        }
        if (options and same(arg, "--status")) {
            status = true;
            continue;
        }
        if (options and same(arg, "--strict")) {
            strict = true;
            continue;
        }
        if (options and same(arg, "--warn")) continue;
        if (options and same(arg, "--ignore-missing")) {
            ignore_missing = true;
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |flag| switch (flag) {
                'c' => check = true,
                'z' => zero = true,
                'b' => binary = true,
                't' => binary = false,
                'w' => {},
                else => return bad(),
            };
        } else files.push(arg);
    }
    if ((quiet or status or strict or ignore_missing) and !check or tag and check or zero and check) return bad();
    if (files.items.len == 0) files.push("-");
    var failed = false;
    const prog = u.applet_name;
    for (files.items) |file| {
        if (!check) {
            const value = digest(Hash, file, length, false) orelse {
                failed = true;
                continue;
            };
            const escape = !zero and escaped(file);
            if (escape) u.out("\\");
            if (tag) {
                u.out(label);
                if (length != Hash.digest_length) u.outf("-{d}", .{length * 8});
                u.out(" (");
                if (zero) u.out(file) else printName(file);
                u.outf(") = {s}", .{value});
                u.out(if (zero) &.{0} else "\n");
            } else {
                u.out(value);
                u.out(if (binary) " *" else "  ");
                if (zero) u.out(file) else printName(file);
                u.out(if (zero) &.{0} else "\n");
            }
            continue;
        }
        const data = input.read(file, status) orelse {
            failed = true;
            continue;
        };
        const records = input.records(data, '\n');
        var valid: usize = 0;
        var checked: usize = 0;
        var improper: usize = 0;
        var mismatched: usize = 0;
        var unreadable: usize = 0;
        for (records.items) |record| {
            var line = record.text;
            if (line.len == 0 or line[0] == '#') continue;
            const escape = line[0] == '\\';
            if (escape) line = line[1..];
            var len: usize = Hash.digest_length * 2;
            var hex: []const u8 = undefined;
            var raw_name: []const u8 = undefined;
            if (Hash == Blake) { // the length of the digest is that of its text
                if (std.mem.startsWith(u8, line, label ++ "-")) {
                    const space = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
                    len = (std.fmt.parseInt(usize, line[label.len + 1 .. space], 10) catch 0) / 4;
                    line = std.mem.concat(u.alloc, u8, &.{ label, line[space..] }) catch @panic("oom");
                } else if (!std.mem.startsWith(u8, line, label ++ " (")) len = std.mem.indexOfScalar(u8, line, ' ') orelse 0;
                if (len == 0 or len % 2 != 0 or len > 128) {
                    improper += 1;
                    if (strict) failed = true;
                    continue;
                }
            }
            if (std.mem.startsWith(u8, line, label ++ " (")) {
                const end = std.mem.lastIndexOf(u8, line, ") = ") orelse {
                    {
                    improper += 1;
                    if (strict) failed = true;
                }
                    continue;
                };
                raw_name = line[label.len + 2 .. end];
                hex = line[end + 4 ..];
            } else {
                if (line.len < len + 2 or line[len] != ' ' or line[len + 1] != ' ' and line[len + 1] != '*') {
                    {
                    improper += 1;
                    if (strict) failed = true;
                }
                    continue;
                }
                hex = line[0..len];
                raw_name = line[len + 2 ..];
            }
            if (hex.len != len) {
                {
                    improper += 1;
                    if (strict) failed = true;
                }
                continue;
            }
            var expected: [Hash.digest_length]u8 = undefined;
            _ = std.fmt.hexToBytes(expected[0 .. len / 2], hex) catch {
                {
                    improper += 1;
                    if (strict) failed = true;
                }
                continue;
            };
            const filename = if (escape) unescape(raw_name) orelse {
                {
                    improper += 1;
                    if (strict) failed = true;
                }
                continue;
            } else raw_name;
            valid += 1;
            if (ignore_missing and u.stat(filename, true) == null) continue;
            const actual = digest(Hash, filename, len / 2, status) orelse {
                failed = true;
                unreadable += 1;
                if (!status) printStatus(filename, "FAILED open or read");
                continue;
            };
            checked += 1;
            if (!std.ascii.eqlIgnoreCase(actual, hex)) {
                failed = true;
                mismatched += 1;
                if (!status) printStatus(filename, "FAILED");
            } else if (!quiet and !status) printStatus(filename, "OK");
        }
        if (valid == 0) {
            if (!status) u.errf("{s}: {s}: no properly formatted checksum lines found\n", .{ prog, file });
        } else if (!status) {
            if (improper > 0) u.errf("{s}: WARNING: {d} line{s} {s} improperly formatted\n", .{ prog, improper, if (improper == 1) "" else "s", if (improper == 1) "is" else "are" });
            if (unreadable > 0) u.errf("{s}: WARNING: {d} listed file{s} could not be read\n", .{ prog, unreadable, if (unreadable == 1) "" else "s" });
            if (mismatched > 0) u.errf("{s}: WARNING: {d} computed checksum{s} did NOT match\n", .{ prog, mismatched, if (mismatched == 1) "" else "s" });
        }
        if (valid == 0 or checked == 0) failed = true;
    }
    return if (failed) 1 else 0;
}
fn printStatus(name: []const u8, result: []const u8) void {
    if (escaped(name)) u.out("\\");
    printName(name);
    u.outf(": {s}\n", .{result});
}
fn badLength(value: []const u8) u8 {
    u.errf("{s}: invalid length: '{s}'\n", .{ u.applet_name, value });
    return 1;
}
fn bad() u8 {
    u.errf("checksum: invalid option\n", .{});
    return 1;
}
