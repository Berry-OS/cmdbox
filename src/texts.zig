// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

//! The long help texts (src/texts), compressed all together by texts/pack.zig.
const std = @import("std");
const u = @import("util.zig");
const Inflate = @import("inflate.zig").Inflate;

var all: []const u8 = "";

/// The contents of src/texts/NAME.
pub fn text(name: []const u8) []const u8 {
    if (all.len == 0) {
        var in: std.Io.Reader = .fixed(@embedFile("texts"));
        const z = u.alloc.create(Inflate) catch return "";
        z.init(&in);
        var o = u.Vec(u8).init(u.alloc);
        while (z.next() catch null) |part| o.pushSlice(part);
        u.alloc.destroy(z);
        all = o.items;
    }
    var rest = all;
    while (rest.len > 1) {
        const line = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
        const end = std.mem.indexOfScalarPos(u8, rest, line, 0) orelse break;
        if (u.same(rest[1..line], name)) return rest[line + 1 .. end];
        rest = rest[end..];
    }
    return "";
}
