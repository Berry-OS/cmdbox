// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// zstd unzstd zstdcat
const std = @import("std");
const u = @import("util.zig");
const g = @import("getopt.zig");
const z = @import("zstdcodec.zig");
const linux = std.os.linux;

const Options = struct { mode: enum { compress, decompress, check, list } = .compress, stdout: bool = false, output: ?[]const u8 = null, force: bool = false, remove: bool = false, recursive: bool = false, quiet: u8 = 0, level: i32 = 3, checksum: bool = true, long: ?u5 = null, no_size: bool = false, dict: ?*z.Dict = null };
var o = Options{};

pub fn zstd(args: []const []const u8) u8 {
    return run(args);
}
pub fn unzstd(args: []const []const u8) u8 {
    o.mode = .decompress;
    return run(args);
}
pub fn zstdcat(args: []const []const u8) u8 {
    o.mode = .decompress;
    o.stdout = true;
    o.force = true;
    return run(args);
}
fn fail(comptime fmt: []const u8, args: anytype) u8 {
    if (o.quiet < 2) u.errf("zstd: " ++ fmt ++ " \n", args);
    return 1;
}
fn run(args_in: []const []const u8) u8 {
    const opts = [_]g.Opt{
        .{ .name = "compress", .key = 'z' },
        .{ .name = "decompress", .key = 'd' },
        .{ .name = "uncompress", .key = 'd' },
        .{ .name = "test", .key = 't' },
        .{ .name = "list", .key = 'l' },
        .{ .name = "stdout", .key = 'c' },
        .{ .key = 'o', .arg = .req },
        .{ .name = "force", .key = 'f' },
        .{ .name = "keep", .key = 'k' },
        .{ .name = "rm", .key = 128 },
        .{ .key = 'r' },
        .{ .name = "quiet", .key = 'q' },
        .{ .name = "verbose", .key = 'v' },
        .{ .name = "check", .key = 129 },
        .{ .name = "no-check", .key = 130 },
        .{ .key = 'C' },
        .{ .name = "long", .key = 131, .arg = .opt },
        .{ .name = "fast", .key = 132, .arg = .opt },
        .{ .name = "ultra", .key = 133 },
        .{ .name = "threads", .key = 'T', .arg = .req },
        .{ .key = 'B', .arg = .req },
        .{ .name = "memory", .key = 'M', .arg = .req },
        .{ .name = "adapt", .key = 134, .arg = .opt },
        .{ .name = "sparse", .key = 134 },
        .{ .name = "no-sparse", .key = 134 },
        .{ .name = "single-thread", .key = 134 },
        .{ .name = "rsyncable", .key = 134 },
        .{ .name = "progress", .key = 134 },
        .{ .name = "no-progress", .key = 134 },
        .{ .name = "content-size", .key = 134 },
        .{ .name = "no-content-size", .key = 135 },
        .{ .name = "no-dictID", .key = 134 },
        .{ .name = "size-hint", .key = 137, .arg = .req },
        .{ .name = "stream-size", .key = 137, .arg = .req },
        .{ .name = "priority", .key = 137, .arg = .req },
        .{ .name = "auto-threads", .key = 137, .arg = .req },
        .{ .name = "target-compressed-block-size", .key = 137, .arg = .req },
        .{ .name = "format", .key = 138, .arg = .req },
        .{ .name = "filelist", .key = 139, .arg = .req },
        .{ .name = "output-dir-flat", .key = 140, .arg = .req },
        .{ .name = "exclude-compressed", .key = 141 },
        .{ .key = 'D', .arg = .req },
        .{ .name = "patch-from", .key = 136, .arg = .req },
        .{ .key = 'h' },
        .{ .key = 'H' },
        .{ .key = 'V' },
    } ++ g.help_version;
    // -19 is a level: take the digits out of the option words
    var args = u.Vec([]const u8).init(u.alloc);
    var ended = false;
    for (args_in) |a| {
        if (u.same(a, "--")) ended = true;
        if (ended or a.len < 2 or a[0] != '-' or a[1] == '-') {
            args.push(a);
            continue;
        }
        var rest = u.Vec(u8).init(u.alloc);
        var i: usize = 0;
        while (i < a.len) {
            if (std.ascii.isDigit(a[i])) {
                const from = i;
                while (i < a.len and std.ascii.isDigit(a[i])) i += 1;
                o.level = std.fmt.parseInt(i32, a[from..i], 10) catch 99;
                continue;
            }
            rest.push(a[i]);
            i += 1;
            if (std.mem.indexOfScalar(u8, "oTBMD", a[i - 1]) != null) {
                rest.pushSlice(a[i..]);
                break;
            }
        }
        if (rest.items.len > 1) args.push(rest.items);
    }
    var p = g.Parser.init("zstd", args.items, &opts);
    var ultra = false;
    var out_dir: ?[]const u8 = null;
    var skip_packed = false;
    while (p.next() catch return 1) |it| {
        if (g.commonText("zstd", it.key)) |rc| return rc;
        switch (it.key) {
            'z' => o.mode = .compress,
            'd' => o.mode = .decompress,
            't' => o.mode = .check,
            'l' => o.mode = .list,
            'c' => o.stdout = true,
            'o' => o.output = it.val.?,
            'f' => o.force = true,
            'k' => o.remove = false,
            128 => o.remove = true,
            'r' => o.recursive = true,
            'q' => o.quiet += 1,
            129, 'C' => o.checksum = true,
            130 => o.checksum = false,
            131 => o.long = if (it.val) |v| std.fmt.parseInt(u5, v, 10) catch return fail("incorrect parameter: --long={s}", .{v}) else 27,
            132 => o.level = 1,
            133 => ultra = true,
            135 => o.no_size = true,
            138 => if (!u.same(it.val.?, "zstd")) return fail("--format={s} is not supported", .{it.val.?}),
            139 => {
                const list_text = @import("input.zig").read(it.val.?, false) orelse return 1;
                var lines = std.mem.splitScalar(u8, list_text, '\n');
                while (lines.next()) |line| if (line.len > 0) p.operands.push(line);
            },
            140 => out_dir = it.val.?,
            141 => skip_packed = true,
            'D', 136 => {
                const f = u.File.open(it.val.?, .{ .ACCMODE = .RDONLY }, 0) orelse return fail("can't stat {s} : {s} -- ignored", .{ it.val.?, "No such file or directory" });
                defer f.close();
                const data = @import("input.zig").readFd(f.fd) orelse return fail("{s}: read error", .{it.val.?});
                if (it.key == 136) {
                    // the old file is a dictionary that must fit into the window
                    o.dict = z.Dict.raw(data);
                    o.long = @max(o.long orelse 10, @min(31, 64 - @clz(@as(u64, 2 * data.len) | 1 << 20)));
                } else o.dict = z.Dict.create(data) catch return fail("{s}: Dictionary is corrupted", .{it.val.?});
            },
            'h', 'H' => {
                u.out(u.helpText("zstd"));
                return 0;
            },
            'V' => {
                u.out("zstd (cmdbox)\n");
                return 0;
            },
            else => {},
        }
    }
    if (o.long) |w| if (w < 10 or w > 31) return fail("incorrect window size", .{});
    const top: i32 = if (ultra) 22 else 19;
    if (o.level > top) {
        if (o.quiet == 0) u.errf("Warning : compression level higher than max, reduced to {d} \n", .{top});
        o.level = top;
    }
    if (o.output != null and u.same(o.output.?, "-")) {
        o.stdout = true;
        o.output = null;
    }
    var files = u.Vec([]const u8).init(u.alloc);
    var rc: u8 = 0;
    for (p.operands.items) |name| if (!collect(name, &files)) {
        rc = 1;
    };
    if (p.operands.items.len == 0) files.push("-");
    if (o.mode == .list) {
        u.out("Frames  Skips  Compressed  Uncompressed  Ratio  Check  Filename\n");
        for (files.items) |name| if (!list(name)) {
            rc = 1;
        };
        return rc;
    }
    if (o.output) |name| { // everything goes into this one file
        const fd = create(name, 0o666) orelse return 1;
        for (files.items) |file| if (!one(file, fd, null)) {
            rc = 1;
        };
        _ = linux.close(fd);
        if (rc != 0 and !u.same(name, "/dev/null")) _ = linux.unlink(u.zstr(name));
        if (rc == 0 and o.remove) for (files.items) |file| if (!u.same(file, "-")) {
            _ = linux.unlink(u.zstr(file));
        };
        return rc;
    }
    for (files.items) |name| {
        if (o.stdout or o.mode == .check or u.same(name, "-")) {
            if (!one(name, 1, null)) rc = 1;
            continue;
        }
        var target: []const u8 = undefined;
        if (o.mode == .compress) {
            target = std.mem.concat(u.alloc, u8, &.{ name, ".zst" }) catch return 1;
        } else if (std.mem.endsWith(u8, name, ".tzst")) {
            target = std.mem.concat(u.alloc, u8, &.{ name[0 .. name.len - 5], ".tar" }) catch return 1;
        } else if (std.mem.endsWith(u8, name, ".zst") and name.len > 4) {
            target = name[0 .. name.len - 4];
        } else {
            rc = fail("{s}: unknown suffix (.zst/.tzst expected). Can't derive the output file name. Specify it with -o dstFileName. Ignoring.", .{name});
            continue;
        }
        if (u.stat(name, true) == null) {
            rc = fail("can't stat {s} : {s} -- ignored", .{ name, "No such file or directory" });
            continue;
        }
        if (skip_packed and o.mode == .compress) {
            const packed_names = [_][]const u8{ ".zst", ".tzst", ".gz", ".tgz", ".bz2", ".xz", ".txz", ".lz4", ".lzma", ".zip", ".7z", ".jpg", ".jpeg", ".png", ".webp", ".mp4", ".webm", ".mp3", ".rar", ".br" };
            if (for (packed_names) |x| {
                if (std.mem.endsWith(u8, name, x)) break true;
            } else false) continue;
        }
        if (out_dir) |d| {
            _ = @import("arcutil.zig").mkdirp("", d, true);
            target = u.joinPath(d, u.basename(target));
        }
        const fd = create(target, 0o600) orelse {
            rc = 1;
            continue;
        };
        const good = one(name, fd, target);
        _ = linux.close(fd);
        if (!good) {
            _ = linux.unlink(u.zstr(target));
            rc = 1;
        } else if (o.remove) _ = linux.unlink(u.zstr(name));
    }
    return rc;
}
fn collect(name: []const u8, files: *u.Vec([]const u8)) bool {
    if (!u.same(name, "-") and u.isDir(name)) {
        if (!o.recursive) {
            _ = fail("{s} is a directory -- ignored", .{name});
            return false;
        }
        var ents = u.Vec(u.DirEnt).init(u.alloc);
        if (!u.listDir(name, &ents)) return false;
        for (ents.items) |e| {
            const path = u.joinPath(name, e.name);
            const st = u.stat(path, false) orelse continue;
            if (st.mode & linux.S.IFMT != linux.S.IFREG and st.mode & linux.S.IFMT != linux.S.IFDIR) continue;
            _ = collect(path, files);
        }
        return true;
    }
    files.push(name);
    return true;
}
fn create(name: []const u8, mode: u32) ?i32 {
    if (!o.force and u.stat(name, false) != null and !u.same(name, "/dev/null")) {
        if (o.quiet > 0 or !u.isTty(0)) {
            _ = fail("{s} already exists; not overwritten", .{name});
            return null;
        }
        u.errf("zstd: {s} already exists; overwrite (y/n) ? ", .{name});
        var b: [64]u8 = undefined;
        const n = linux.read(0, &b, b.len);
        if (!u.ok(n) or n == 0 or b[0] != 'y' and b[0] != 'Y') return null;
    }
    const f = u.File.open(name, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode) orelse {
        _ = fail("{s}: cannot create the file", .{name});
        return null;
    };
    return f.fd;
}
const Out = struct { fd: i32, total: u64 = 0 };
fn put(ctx: *anyopaque, data: []const u8) z.Error!void {
    const out: *Out = @ptrCast(@alignCast(ctx));
    out.total += data.len;
    if (out.fd >= 0 and !(u.File{ .fd = out.fd }).write(data)) return error.Io;
}
pub fn message(e: z.Error) []const u8 {
    return switch (e) {
        error.Corrupt => "Data corruption detected",
        error.Truncated => "premature end",
        error.Checksum => "Restored data doesn't match checksum",
        error.Unsupported => "Unsupported frame parameter",
        error.WindowTooBig => "Frame requires too much memory for decoding (use --long=31)",
        error.Io => "read or write error",
        error.WrongDict => "Dictionary mismatch",
        error.NotZstd => "unsupported format",
    };
}
fn one(name: []const u8, out_fd: i32, target: ?[]const u8) bool {
    const standard = u.same(name, "-");
    var fd: i32 = 0;
    if (!standard) {
        const rc = u.open(u.zstr(name), .{ .ACCMODE = .RDONLY }, 0);
        if (!u.ok(rc)) {
            _ = fail("can't stat {s} : {s} -- ignored", .{ name, u.strerr(u.errno(rc)) });
            return false;
        }
        fd = @intCast(rc);
    } else if (o.mode != .compress and u.isTty(0)) {
        _ = fail("stdin is a console, aborting", .{});
        return false;
    }
    defer if (!standard) {
        _ = linux.close(fd);
    };
    if (o.mode == .compress and out_fd == 1 and !o.force and u.isTty(1)) {
        _ = fail("stdout is a console, aborting", .{});
        return false;
    }
    const shown = if (standard) "/*stdin*\\" else name;
    var out = Out{ .fd = if (o.mode == .check) -1 else out_fd };
    const sink = z.Sink{ .ctx = &out, .put = put };
    const st = u.statFd(fd);
    var read: u64 = 0;
    if (o.mode == .compress) {
        const regular = !standard and st != null and st.?.mode & linux.S.IFMT == linux.S.IFREG;
        // files of /proc say they are empty
        const size: ?u64 = if (regular and !o.no_size and st.?.size > 0) st.?.size else null;
        const e = z.Encoder.create(sink, o.level, size, o.checksum, o.long, o.dict);
        defer e.destroy();
        const buf = u.alloc.alloc(u8, 1 << 17) catch return false;
        defer u.alloc.free(buf);
        while (true) {
            const rc = linux.read(fd, buf.ptr, buf.len);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) {
                _ = fail("{s}: {s}", .{ shown, u.strerr(u.errno(rc)) });
                return false;
            }
            if (rc == 0) break;
            read += rc;
            e.write(buf[0..rc]) catch {
                _ = fail("{s}: write error, or the file has changed", .{shown});
                return false;
            };
        }
        e.finish() catch {
            _ = fail("{s}: write error, or the file has changed", .{shown});
            return false;
        };
    } else {
        var src = z.Source.file(fd);
        defer src.deinit();
        const d = z.Decoder.create(&src, sink);
        defer d.destroy();
        if (o.long) |w| d.limit = @max(d.limit, @as(u64, 1) << w);
        d.check = o.checksum;
        d.dict = o.dict;
        d.run() catch |e| {
            if (e == error.NotZstd and o.force and o.stdout and o.mode == .decompress) { // zstdcat of a plain file
                while (true) {
                    const part = src.peek(65536) catch return false;
                    if (part.len == 0) return true;
                    put(&out, part) catch return false;
                    src.pos += part.len;
                }
            }
            _ = fail("{s}: {s}", .{ shown, message(e) });
            return false;
        };
        read = src.total;
    }
    if (target) |t| if (st) |s| {
        _ = linux.fchmod(out_fd, s.mode & 0o777);
        _ = u.setTimes(t, s, true);
    };
    if (o.quiet == 0 and (!o.stdout and !standard)) {
        if (o.mode == .compress) {
            const pct = if (read == 0) 0 else @as(f64, @floatFromInt(out.total)) * 100 / @as(f64, @floatFromInt(read));
            u.errf("{s} :{d: >6.2}%   ({d} => {d} bytes, {s}) \n", .{ shown, pct, read, out.total, target orelse o.output orelse "" });
        } else u.errf("{s}: {d} bytes \n", .{ shown, out.total });
    }
    return true;
}
fn human(v: u64, buf: []u8) []const u8 {
    if (v < 1024) return u.bufPrint(buf, "{d}   B", .{v}) catch "";
    var x: f64 = @floatFromInt(v);
    var k: usize = 0;
    while (x >= 1024 and k < 4) : (k += 1) x /= 1024;
    return u.bufPrint(buf, "{d:.2} {c}iB", .{ x, "KMGT"[k - 1] }) catch "";
}
/// Walk through the frames without decoding them.
fn list(name: []const u8) bool {
    const f = u.File.open(name, .{ .ACCMODE = .RDONLY }, 0) orelse {
        _ = fail("can't stat {s} : No such file or directory -- ignored", .{name});
        return false;
    };
    defer f.close();
    var data = @import("bulk.zig").Text.open(f.fd, 0);
    defer data.deinit();
    data.window = 4096;
    var frames: usize = 0;
    var skips: usize = 0;
    var size: ?u64 = 0;
    var check = false;
    var p: u64 = 0;
    const good = while (p < data.size) {
        if (p + 8 > data.size) break false;
        const h8 = data.slice(p, 8);
        const m = std.mem.readInt(u32, h8[0..4], .little);
        if (m & 0xFFFFFFF0 == 0x184D2A50) {
            p += 8 + @as(u64, std.mem.readInt(u32, h8[4..8], .little));
            skips += 1;
            continue;
        }
        if (m != 0xFD2FB528) break false;
        const desc = h8[4];
        p += 5;
        const single = desc & 32 != 0;
        if (!single) p += 1;
        p += ([_]usize{ 0, 1, 2, 4 })[desc & 3];
        const n = ([_]usize{ @intFromBool(single), 2, 4, 8 })[desc >> 6];
        if (p + n + 3 > data.size) break false;
        var v: u64 = 0;
        for (data.slice(p, n), 0..) |b, i| v |= @as(u64, b) << @intCast(8 * i);
        if (n == 0) size = null else if (size) |s| size = s + v + @as(u64, if (n == 2) 256 else 0);
        p += n;
        while (true) {
            if (p + 3 > data.size) break;
            const h = std.mem.readInt(u24, data.slice(p, 3)[0..3], .little);
            p += 3 + @as(u64, if (h >> 1 & 3 == 1) 1 else h >> 3);
            if (h & 1 != 0) break;
        }
        if (desc & 4 != 0) p += 4;
        check = desc & 4 != 0;
        frames += 1;
    } else p == data.size;
    if (!good) {
        _ = fail("File \"{s}\" not compressed by zstd, or truncated", .{name});
        return false;
    }
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    u.outf("{d: >6}  {d: >5}  {s: >10}  ", .{ frames, skips, human(data.size, &b1) });
    if (size) |s| u.outf("{s: >12}  {d: >5.3}  ", .{ human(s, &b2), @as(f64, @floatFromInt(s)) / @as(f64, @floatFromInt(data.size)) }) else u.out("                     ");
    u.outf("{s: >5}  {s}\n", .{ if (check) "XXH64" else "None", name });
    return true;
}
