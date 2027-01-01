// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

//! The long help texts (src/texts) and functions for zsh (src/zfunc), each directory compressed by texts/pack.zig.
const std = @import("std");
const u = @import("util.zig");
const Inflate = @import("inflate.zig").Inflate;

var texts: []const u8 = "";
var functions: []const u8 = "";

/// The contents of src/texts/NAME.
pub fn text(name: []const u8) []const u8 {
    return find(&texts, @embedFile("texts"), name) orelse "";
}
/// The contents of src/zfunc/NAME.
pub fn function(name: []const u8) ?[]const u8 {
    return find(&functions, @embedFile("zfunc"), name);
}
fn find(all: *[]const u8, compressed: []const u8, name: []const u8) ?[]const u8 {
    if (all.len == 0) {
        var in: std.Io.Reader = .fixed(compressed);
        const z = u.alloc.create(Inflate) catch return null;
        z.init(&in);
        var o = u.Vec(u8).init(u.alloc);
        while (z.next() catch null) |part| o.pushSlice(part);
        u.alloc.destroy(z);
        all.* = o.items;
    }
    var rest = all.*;
    while (rest.len > 1) {
        const line = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
        const end = std.mem.indexOfScalarPos(u8, rest, line, 0) orelse break;
        if (u.same(rest[1..line], name)) return rest[line + 1 .. end];
        rest = rest[end..];
    }
    return null;
}
