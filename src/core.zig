// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// core.zig - echo and basename
const std = @import("std");
const u = @import("util.zig");

const out = u.out;

// ================= echo =================
pub fn echo(args: []const []const u8) u8 {
    var newline = true;
    var esc = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        const flag = args[i][1..];
        for (flag) |c| {
            if (c != 'n' and c != 'e' and c != 'E') break;
        } else {
            for (flag) |c| switch (c) {
                'n' => newline = false,
                'e' => esc = true,
                'E' => esc = false,
                else => unreachable,
            };
            continue;
        }
        break;
    }
    const first = i;
    const was = u.collect(); // one write(2), not one per word
    defer u.endBuffer(was);
    var arena = u.Arena.init(u.alloc);
    defer arena.deinit();
    for (args[first..], first..) |arg, ai| {
        if (ai > first) out(" ");
        if (esc) {
            const value = @import("printf.zig").echoEscapes(arena.allocator(), arg) orelse {
                out(arg);
                continue;
            };
            out(value.bytes);
            if (value.stop) return 0;
        } else {
            out(arg);
        }
    }
    if (newline) out("\n");
    return 0;
}

// ================= basename =================
pub fn basenameApp(args: []const []const u8) u8 {
    var multiple = false;
    var zero = false;
    var suffix: ?[]const u8 = null;
    var names = u.Vec([]const u8).init(u.alloc);
    defer names.deinit(); // runs inside the shell
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options and std.mem.eql(u8, arg, "--")) {
            options = false;
            continue;
        }
        if (options and std.mem.eql(u8, arg, "--multiple")) {
            multiple = true;
            continue;
        }
        if (options and std.mem.eql(u8, arg, "--zero")) {
            zero = true;
            continue;
        }
        if (options and std.mem.startsWith(u8, arg, "--suffix=")) {
            suffix = arg[9..];
            multiple = true;
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            var k: usize = 1;
            while (k < arg.len) : (k += 1) switch (arg[k]) {
                'a' => multiple = true,
                'z' => zero = true,
                's' => {
                    multiple = true;
                    if (k + 1 < arg.len) suffix = arg[k + 1 ..] else {
                        i += 1;
                        if (i == args.len) return 1;
                        suffix = args[i];
                    }
                    break;
                },
                else => return 1,
            };
        } else {
            options = false;
            names.push(arg);
        }
    }
    if (names.items.len == 0 or !multiple and names.items.len > 2) return 1;
    if (!multiple and names.items.len == 2) {
        suffix = names.items[1];
        names.items.len = 1;
    }
    for (names.items) |name| {
        var result = if (name.len == 0) name else u.basename(name);
        if (suffix) |ending| if (ending.len > 0 and result.len > ending.len and std.mem.endsWith(u8, result, ending)) {
            result = result[0 .. result.len - ending.len];
        };
        out(result);
        if (zero) out(&.{0}) else out("\n");
    }
    return 0;
}
