// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Run by build.zig on the host: pack OUT FILE... writes the files as one deflate stream,
// each after "\x00NAME\n". texts.zig reads that.  With -c before OUT, lines that are only a shell comment are left out.
const std = @import("std");
const flate = std.compress.flate;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.toSlice(a);
    const code = std.mem.eql(u8, args[1], "-c");
    if (code) args = args[1..];
    var out: std.Io.Writer.Allocating = try .initCapacity(a, 1 << 20);
    var z = try flate.Compress.init(&out.writer, try a.alloc(u8, 2 * flate.max_window_len), .raw, .best);
    for (args[2..]) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
        try z.writer.print("\x00{s}\n", .{std.fs.path.basename(path)});
        if (!code) {
            try z.writer.writeAll(text);
            continue;
        }
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trimStart(u8, line, " \t");
            if (!std.mem.startsWith(u8, t, "#")) try z.writer.print("{s}\n", .{line});
        }
    }
    try z.writer.writeByte(0);
    try z.finish();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = out.written() });
}
