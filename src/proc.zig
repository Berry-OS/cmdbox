// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Starting commands, for the applets that take one as operands.
const std = @import("std");
const u = @import("util.zig");
const linux = std.os.linux;

/// Become `cmd`. On failure: a message, and 127 (not found) or 126 to exit with.
pub fn exec(prog: []const u8, cmd: []const []const u8) u8 {
    var buf: [u.PATH_MAX]u8 = undefined;
    var e: linux.E = .NOENT;
    if (u.findInPath(cmd[0], &buf)) |path| {
        var argv = u.Vec([:0]const u8).init(u.alloc);
        for (cmd) |a| argv.push(u.zstr(a));
        e = u.errno(linux.execve(path.ptr, u.argvp(argv.items), u.envp(&.{})));
    } else if (std.mem.indexOfScalar(u8, cmd[0], '/') != null and u.stat(cmd[0], true) != null) e = .ACCES;
    u.errf("{s}: failed to execute {s}: {s}\n", .{ prog, cmd[0], u.strerr(e) });
    return if (e == .NOENT) 127 else 126;
}
/// Run the applet `args[0]` of this executable in place of the current process.
pub fn execSelf(args: []const []const u8) u8 {
    var argv = u.Vec([:0]const u8).init(u.alloc);
    for (args) |a| argv.push(u.zstr(a));
    _ = linux.execve("/proc/self/exe", u.argvp(argv.items), u.envp(&.{}));
    u.errf("{s}: cannot run {s}\n", .{ u.applet_name, args[0] });
    return 127;
}
/// Wait for a child: its status, or 128 + signal.
pub fn wait(pid: usize) u8 {
    var status: u32 = 0;
    while (u.errno(linux.waitpid(@intCast(pid), &status, 0)) == .INTR) {}
    if (status & 0x7f != 0) return @intCast(128 + (status & 0x7f));
    return @truncate(status >> 8);
}
