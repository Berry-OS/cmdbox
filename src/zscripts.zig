// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// zscripts.zig - the shell scripts that come with gzip, bzip2, xz, zstd and unzip (zgrep, zdiff,
// zless, ...), as one script (texts/zscripts.sh) that the shell applet runs.  $0 is the name of the command.
const std = @import("std");
const u = @import("util.zig");

/// The applet NAME.
pub fn named(comptime name: []const u8) fn ([]const []const u8) u8 {
    return struct {
        fn run(args: []const []const u8) u8 {
            var all = u.Vec([]const u8).init(u.alloc);
            all.pushSlice(&.{ "-c", u.helpText("zscripts.sh"), name });
            all.pushSlice(args);
            return @import("sh.zig").runApplet(all.items);
        }
    }.run;
}
