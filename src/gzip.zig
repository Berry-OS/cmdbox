// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
const std = @import("std");
const u = @import("util.zig");
const Crc32 = @import("crc32.zig").Crc32;
const linux = std.os.linux;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const Deflate = @import("deflate.zig").Deflate;
const inflate = @import("inflate.zig");
var warned = false;
const Options = struct { decode: bool = false, stdout: bool = false, keep: bool = false, force: bool = false, quiet: bool = false, verbose: bool = false, recursive: bool = false, test_only: bool = false, save_name: bool = true, restore_name: bool = false, suffix: []const u8 = ".gz", level: usize = 6, list: bool = false, sync: bool = false };
/// Of the last file: what -v and -l print.
const Info = struct { packed_size: u64 = 0, plain: u64 = 0, crc: u32 = 0, overhead: u64 = 0, garbage: bool = false };
var info = Info{};
var totals = Info{};
var listed: usize = 0;
const same = u.same;
const Sink = struct {
    writer: Writer,
    file: u.File,
    fn init(file: u.File, buffer: []u8) Sink {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .file = file };
    }
    fn drain(writer: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Sink = @fieldParentPtr("writer", writer);
        if (self.file.fd >= 0 and !self.file.write(writer.buffer[0..writer.end])) return error.WriteFailed;
        writer.end = 0;
        var used: usize = 0;
        for (data[0 .. data.len - 1]) |part| {
            if (self.file.fd >= 0 and !self.file.write(part)) return error.WriteFailed;
            used += part.len;
        }
        for (0..splat) |_| {
            const part = data[data.len - 1];
            if (self.file.fd >= 0 and !self.file.write(part)) return error.WriteFailed;
            used += part.len;
        }
        return used;
    }
};
const Source = struct {
    reader: Reader,
    file: u.File,
    total: u64 = 0,
    fn init(file: u.File, buffer: []u8) Source {
        return .{ .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 }, .file = file };
    }
    fn stream(reader: *Reader, writer: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *Source = @alignCast(@fieldParentPtr("reader", reader));
        var buffer: [16384]u8 = undefined;
        const max = limit.minInt(buffer.len);
        if (max == 0) return 0;
        while (true) {
            const rc = linux.read(self.file.fd, &buffer, max);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) return error.ReadFailed;
            if (rc == 0) return error.EndOfStream;
            try writer.writeAll(buffer[0..rc]);
            self.total += rc;
            return rc;
        }
    }
};
const Header = struct { name: ?[]const u8 = null, mtime: u32 = 0 };
fn header(reader: *Reader) !Header {
    const first = try reader.peek(10);
    if (first[0] != 31 or first[1] != 139 or first[2] != 8) return error.BadGzipHeader;
    const flags = first[3];
    var result = Header{ .mtime = std.mem.readInt(u32, first[4..8], .little) };
    var pos: usize = 10;
    if (flags & 4 != 0) {
        const data = try reader.peek(12);
        pos = 12 + std.mem.readInt(u16, data[10..12], .little);
    }
    if (flags & 8 != 0) {
        const start = pos;
        while (true) : (pos += 1) {
            if (pos >= reader.buffer.len) return error.BadGzipHeader;
            const bytes = try reader.peek(pos + 1);
            if (bytes[pos] == 0) {
                result.name = try u.alloc.dupe(u8, u.basename(bytes[start..pos]));
                break;
            }
        }
    }
    return result;
}
/// The bytes before the compressed data.
fn headerSize(reader: *Reader) !u64 {
    const first = try reader.peek(10);
    const flags = first[3];
    var pos: usize = 10;
    if (flags & 4 != 0) pos = 12 + @as(usize, std.mem.readInt(u16, (try reader.peek(12))[10..12], .little));
    for ([_]u8{ 8, 16 }) |bit| if (flags & bit != 0) {
        while ((try reader.peek(pos + 1))[pos] != 0) pos += 1;
        pos += 1;
    };
    return pos + @as(usize, if (flags & 2 != 0) 2 else 0);
}
fn compress(file: u.File, out: *Writer, name: ?[]const u8, st: ?u.Stat, opts: Options) !void {
    var hdr = [_]u8{ 31, 139, 8, 0, 0, 0, 0, 0, 0, 3 };
    if (name != null and opts.save_name) hdr[3] = 8;
    if (st != null and opts.save_name) {
        const seconds: u32 = if (st.?.mtime < 0) 0 else @truncate(@as(u64, @intCast(st.?.mtime)));
        std.mem.writeInt(u32, hdr[4..8], seconds, .little);
    }
    hdr[8] = if (opts.level == 9) 2 else if (opts.level == 1) 4 else 0;
    try out.writeAll(&hdr);
    if (hdr[3] & 8 != 0) {
        try out.writeAll(u.basename(name.?));
        try out.writeByte(0);
    }
    const engine = try u.alloc.create(Deflate);
    defer u.alloc.destroy(engine);
    engine.init(out, opts.level);
    var crc = Crc32.init();
    var size: u32 = 0;
    var buffer: [32768]u8 = undefined;
    while (true) {
        const rc = linux.read(file.fd, &buffer, buffer.len);
        if (u.errno(rc) == .INTR) continue;
        if (!u.ok(rc)) return error.ReadFailed;
        if (rc == 0) break;
        info.plain += rc;
        crc.update(buffer[0..rc]);
        size +%= @truncate(rc);
        try engine.write(buffer[0..rc]);
    }
    try engine.finish();
    var trailer: [8]u8 = undefined;
    std.mem.writeInt(u32, trailer[0..4], crc.final(), .little);
    std.mem.writeInt(u32, trailer[4..8], size, .little);
    try out.writeAll(&trailer);
}
fn decompress(reader: *Reader, out: *Writer, force: bool) !void {
    const engine = try u.alloc.create(inflate.Inflate);
    defer u.alloc.destroy(engine);
    var members: usize = 0;
    while (true) {
        const magic = reader.peek(2) catch |err| {
            if (err == error.EndOfStream and members > 0) return;
            if (err == error.EndOfStream and force and members == 0) {
                _ = try reader.streamRemaining(out);
                return;
            }
            return err;
        };
        if (members == 0 and magic[0] == 31 and magic[1] == 0x9d) {
            // compress(1)
            reader.toss(2);
            info.plain = try @import("lzw.zig").decode(reader, out);
            info.overhead = 3;
            return;
        }
        if (magic[0] != 31 or magic[1] != 139) {
            if (force and members == 0) {
                _ = try reader.streamRemaining(out);
                return;
            }
            if (members == 0) return error.BadGzipHeader;
            // zeros are padding (tapes); say so if there is anything else
            while (true) {
                const rest = reader.peekGreedy(1) catch return;
                for (rest) |b| if (b != 0) {
                    info.garbage = true;
                };
                reader.toss(rest.len);
            }
        }
        if (members == 0) info.overhead = 8 + try headerSize(reader);
        try inflate.skipGzipHeader(reader);
        engine.init(reader);
        var checksum = Crc32.init();
        var count: u32 = 0;
        while (try engine.next()) |bytes| {
            checksum.update(bytes);
            count +%= @truncate(bytes.len);
            info.plain += bytes.len;
            try out.writeAll(bytes);
        }
        info.crc = checksum.final();
        if (try reader.takeInt(u32, .little) != info.crc) return error.WrongGzipChecksum;
        if (try reader.takeInt(u32, .little) != count) return error.WrongGzipSize;
        members += 1;
    }
}
/// "gzip: name: what", after an empty line when it is about the data, as GNU gzip has it.
fn complain(name: []const u8, what: []const u8) bool {
    u.errf("{s}: {s}: {s}\n", .{ prog, name, what });
    return false;
}
fn warn(opts: Options, comptime fmt: []const u8, args: anytype) bool {
    if (!opts.quiet) u.errf("{s}: " ++ fmt ++ "\n", .{prog} ++ args);
    warned = true;
    return true;
}
/// Why the file cannot be opened.
fn whyNot(name: []const u8, flags: linux.O) []const u8 {
    return switch (u.errno(u.open(u.zstr(name), flags, 0))) {
        .SUCCESS, .NOENT => "Permission denied", // it could not be made
        else => |e| u.strerr(e),
    };
}
const known_suffixes = [_][]const u8{ ".gz", ".z", ".taz", ".tgz", "-gz", "-z", "_z" };
/// How long the suffix of a compressed file is; 0 if there is none.
fn suffixOf(name: []const u8, opts: Options) usize {
    if (name.len > opts.suffix.len and std.mem.endsWith(u8, name, opts.suffix)) return opts.suffix.len;
    for (known_suffixes) |x| if (std.ascii.endsWithIgnoreCase(name, x) and u.basename(name).len > x.len) return x.len;
    return 0;
}
fn ratio(plain: u64, compressed: u64, overhead: u64) f64 {
    if (plain == 0) return 0;
    const p: f64 = @floatFromInt(plain);
    const q: f64 = @as(f64, @floatFromInt(compressed)) - @as(f64, @floatFromInt(overhead));
    return 100 * (p - q) / p;
}
fn listLine(name: []const u8, opts: Options, mtime: i64) void {
    if (listed == 0 and !opts.quiet) {
        if (opts.verbose) u.out("method  crc     date  time  ");
        u.outf("{s:>19} {s:>19}  ratio uncompressed_name\n", .{ "compressed", "uncompressed" });
    }
    if (opts.verbose) {
        const dt = @import("datetime.zig");
        const tm = dt.localtime(mtime);
        var when = u.Vec(u8).init(u.alloc);
        dt.format("%b %e %H:%M", .{ .sec = mtime }, &tm, &when);
        u.outf("defla {x:0>8} {s} ", .{ info.crc, when.items });
    }
    u.outf("{d:>19} {d:>19} {d:>5.1}% {s}\n", .{ info.packed_size, info.plain, ratio(info.plain, info.packed_size, info.overhead), name });
    listed += 1;
    totals.packed_size += info.packed_size;
    totals.plain += info.plain;
    totals.overhead = info.overhead;
}
fn process(given: []const u8, opts: Options) bool {
    var name = given;
    const standard = same(name, "-");
    info = .{};
    if (!opts.force and !opts.list and !opts.test_only and standard and u.isTty(if (opts.decode) 0 else 1)) {
        u.errf("{s}: compressed data not {s} a terminal. Use -f to force {s}compression.\nFor help, type: {s} -h\n", .{ prog, if (opts.decode) "read from" else "written to", if (opts.decode) "de" else "", prog });
        return false;
    }
    var st = if (standard) null else u.stat(name, opts.stdout or opts.force or opts.test_only or opts.list);
    if (!standard and st == null and opts.decode and suffixOf(name, opts) == 0) {
        // "gunzip foo" means foo.gz
        for ([_][]const u8{ opts.suffix, ".gz", ".z" }) |x| {
            const longer = u.allocPrint(u.alloc, "{s}{s}", .{ name, x }) catch return false;
            st = u.stat(longer, opts.stdout or opts.force or opts.test_only or opts.list) orelse continue;
            name = longer;
            break;
        }
        if (st == null) return complain(u.allocPrint(u.alloc, "{s}{s}", .{ name, opts.suffix }) catch name, "No such file or directory");
    }
    if (!standard and st == null) return complain(name, "No such file or directory");
    if (st) |x| switch (x.mode & linux.S.IFMT) {
        linux.S.IFDIR => {
            if (!opts.recursive) return warn(opts, "{s} is a directory -- ignored", .{name});
            var entries = u.Vec(u.DirEnt).init(u.alloc);
            if (!u.listDir(name, &entries)) return complain(name, "cannot read the directory");
            var success = true;
            for (entries.items) |entry| {
                const path = u.allocPrint(u.alloc, "{s}/{s}", .{ std.mem.trimEnd(u8, name, "/"), entry.name }) catch return false;
                if (!process(path, opts)) success = false;
            }
            return success;
        },
        linux.S.IFLNK => return complain(name, "Too many levels of symbolic links"),
        linux.S.IFREG => {},
        else => if (!opts.stdout and !opts.test_only and !opts.list and !opts.force) return warn(opts, "{s} is not a directory or a regular file - ignored", .{name}),
    };
    const ending = if (standard) 0 else suffixOf(name, opts);
    const in_place = !opts.stdout and !standard and !opts.test_only and !opts.list;
    if (!opts.decode and ending > 0 and !opts.force and in_place) {
        if (!opts.quiet) u.errf("{s}: {s} already has {s} suffix -- unchanged\n", .{ prog, name, name[name.len - ending ..] });
        return true;
    }
    if (opts.decode and ending == 0 and in_place) return warn(opts, "{s}: unknown suffix -- ignored", .{name});
    if (st != null and st.?.nlink > 1 and !opts.keep and in_place and !opts.force)
        return warn(opts, "{s} has {d} other link{s} -- file ignored", .{ name, st.?.nlink - 1, if (st.?.nlink > 2) "s" else "" });
    const file = if (standard) u.File{ .fd = 0 } else u.File.open(name, .{ .ACCMODE = .RDONLY }, 0) orelse return complain(name, whyNot(name, .{ .ACCMODE = .RDONLY }));
    defer if (!standard) file.close();
    var source_buffer: [65536]u8 = undefined;
    var source = Source.init(file, &source_buffer);
    const shown = if (standard) "stdin" else name;
    const metadata = if (opts.decode) header(&source.reader) catch Header{} else Header{};
    var target: ?[]const u8 = null;
    var output = u.File{ .fd = if (opts.test_only or opts.list) -1 else 1 };
    if (in_place) {
        target = if (!opts.decode) u.allocPrint(u.alloc, "{s}{s}", .{ name, opts.suffix }) catch return false else blk: {
            if (opts.restore_name and metadata.name != null) break :blk u.allocPrint(u.alloc, "{s}/{s}", .{ u.dirname(name), metadata.name.? }) catch return false;
            const stem = name[0 .. name.len - ending];
            const tar = std.ascii.endsWithIgnoreCase(name, ".tgz") or std.ascii.endsWithIgnoreCase(name, ".taz");
            break :blk if (tar) u.allocPrint(u.alloc, "{s}.tar", .{stem}) catch return false else stem;
        };
        if (!opts.force and u.stat(target.?, false) != null) {
            var yes = false;
            if (u.isTty(0)) {
                u.errf("{s}: {s} already exists; do you wish to overwrite (y or n)? ", .{ prog, target.? });
                var answer: [256]u8 = undefined;
                const got = linux.read(0, &answer, answer.len);
                yes = u.ok(got) and got > 0 and (answer[0] == 'y' or answer[0] == 'Y');
                if (!yes) u.err("\tnot overwritten\n");
            } else if (!opts.quiet) u.errf("{s}: {s} already exists;\tnot overwritten\n", .{ prog, target.? });
            if (!yes) {
                warned = true;
                return true;
            }
        }
        const exists = u.stat(target.?, false) != null;
        output = u.File.open(target.?, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = !exists, .TRUNC = exists }, if (st) |value| value.mode & 0o600 else 0o600) orelse return complain(target.?, whyNot(target.?, .{ .ACCMODE = .WRONLY }));
    }
    defer if (target != null) output.close();
    var output_buffer: [16384]u8 = undefined;
    var sink = Sink.init(output, &output_buffer);
    var problem: ?anyerror = null;
    if (opts.decode) {
        decompress(&source.reader, &sink.writer, opts.force and (opts.stdout or standard) and !opts.list and !opts.test_only) catch |e| {
            problem = e;
        };
        info.packed_size = source.total;
    } else {
        compress(file, &sink.writer, if (standard) null else name, st, opts) catch |e| {
            problem = e;
        };
    }
    sink.writer.flush() catch |e| {
        if (problem == null) problem = e;
    };
    if (problem) |e| {
        if (target) |path| _ = linux.unlink(u.zstr(path));
        if (e != error.WriteFailed) u.err("\n");
        return switch (e) {
            error.WriteFailed => complain(target orelse "stdout", "write error"),
            error.ReadFailed => complain(shown, "read error"),
            error.BadGzipHeader => complain(shown, "not in gzip format"),
            error.EndOfStream => complain(shown, "unexpected end of file"),
            error.WrongGzipChecksum => complain(shown, "invalid compressed data--crc error"),
            error.WrongGzipSize => complain(shown, "invalid compressed data--length error"),
            else => complain(shown, "invalid compressed data--format violated"),
        };
    }
    if (opts.list) {
        const stem = if (standard) "stdout" else name[0 .. name.len - ending];
        listLine(if (opts.restore_name and metadata.name != null) metadata.name.? else stem, opts, if (metadata.mtime > 0) metadata.mtime else if (st) |x| x.mtime else u.nowSecs());
    }
    if (info.garbage) {
        if (!opts.quiet) u.err("\n");
        _ = warn(opts, "{s}: decompression OK, trailing garbage ignored", .{shown});
    }
    if (target) |path| {
        if (st) |original| {
            var attributes = original;
            if (opts.decode and opts.restore_name and metadata.mtime > 0) {
                attributes.mtime = metadata.mtime;
                attributes.mtime_nsec = 0;
            }
            _ = linux.fchown(output.fd, original.uid, original.gid);
            _ = linux.fchmod(output.fd, @intCast(original.mode & 0o7777));
            _ = u.setTimes(path, attributes, true);
            if (!opts.decode) info.packed_size = if (u.stat(path, false)) |x| x.size else 0;
        }
        if (opts.sync) _ = linux.fsync(output.fd);
        if (!opts.keep and !u.ok(linux.unlink(u.zstr(name)))) return complain(name, "cannot remove");
    }
    if (opts.verbose and !opts.quiet and !opts.list and !(opts.stdout and !opts.test_only)) {
        if (opts.test_only) u.errf("{s}:\t OK\n", .{shown}) else {
            const overhead = if (opts.decode) info.overhead else 18 + @as(u64, if (opts.save_name) u.basename(name).len + 1 else 0);
            u.errf("{s}:\t{d:>5.1}% -- {s} {s}\n", .{ shown, ratio(info.plain, info.packed_size, overhead), if (opts.keep) "created" else "replaced with", target orelse "stdout" });
        }
    }
    return true;
}
var prog: []const u8 = "gzip";
pub fn gzip(args: []const []const u8) u8 {
    return run(args, false, false);
}
pub fn gunzip(args: []const []const u8) u8 {
    return run(args, true, false);
}
pub fn zcat(args: []const []const u8) u8 {
    return run(args, true, true);
}
fn run(args: []const []const u8, decode: bool, stdout: bool) u8 {
    const g = @import("getopt.zig");
    prog = "gzip";
    warned = false;
    listed = 0;
    totals = .{};
    var opts = Options{ .decode = decode, .stdout = stdout };
    const table = [_]g.Opt{
        .{ .name = "stdout", .key = 'c' },    .{ .name = "to-stdout", .key = 'c' },  .{ .name = "decompress", .key = 'd' },
        .{ .name = "uncompress", .key = 'd' }, .{ .name = "force", .key = 'f' },      .{ .name = "help", .key = 'h' },
        .{ .name = "keep", .key = 'k' },      .{ .name = "list", .key = 'l' },       .{ .name = "license", .key = 'L' },
        .{ .name = "no-name", .key = 'n' },   .{ .name = "name", .key = 'N' },       .{ .name = "quiet", .key = 'q' },
        .{ .name = "silent", .key = 'q' },    .{ .name = "recursive", .key = 'r' },  .{ .name = "suffix", .key = 'S', .arg = .req },
        .{ .name = "test", .key = 't' },      .{ .name = "verbose", .key = 'v' },    .{ .name = "version", .key = 'V' },
        .{ .name = "fast", .key = '1' },      .{ .name = "best", .key = '9' },       .{ .name = "rsyncable", .key = 200 },
        .{ .name = "synchronous", .key = 201 }, .{ .name = "ascii", .key = 'a' },   .{ .key = '2' }, .{ .key = '3' },
        .{ .key = '4' },                      .{ .key = '5' },                       .{ .key = '6' }, .{ .key = '7' }, .{ .key = '8' },
    };
    var o = g.Parser.init(prog, args, &table);
    while (o.next() catch return 1) |item| switch (item.key) {
        'c' => opts.stdout = true,
        'd' => opts.decode = true,
        'f' => opts.force = true,
        'h' => {
            u.out(u.helpText("gzip"));
            return 0;
        },
        'k' => opts.keep = true,
        'l' => {
            opts.list = true;
            opts.decode = true;
        },
        'L', 'V' => {
            u.out("gzip 1.14 (cmdbox)\nCopyright (C) 2026 Yuichiro Nakada / Project Berry Linux\nThis program is under the Mozilla Public License, version 2.0.\n");
            return 0;
        },
        'n', 'N' => {
            opts.save_name = item.key == 'N';
            opts.restore_name = item.key == 'N';
        },
        'q' => opts.quiet = true,
        'r' => opts.recursive = true,
        'S' => opts.suffix = item.val.?,
        't' => {
            opts.decode = true;
            opts.test_only = true;
        },
        'v' => opts.verbose = true,
        '1'...'9' => opts.level = item.key - '0',
        201 => opts.sync = true,
        else => {},
    };
    if (opts.suffix.len == 0 and !opts.decode) {
        u.errf("{s}: invalid suffix ''\n", .{prog});
        return 1;
    }
    var files = o.operands;
    if (files.items.len == 0) files.push("-");
    var failed = false;
    for (files.items) |name| if (!process(name, opts)) {
        failed = true;
    };
    if (opts.list and listed > 1 and !opts.quiet) {
        if (opts.verbose) u.outf("{s:28}", .{""});
        u.outf("{d:>19} {d:>19} {d:>5.1}% (totals)\n", .{ totals.packed_size, totals.plain, ratio(totals.plain, totals.packed_size, totals.overhead) });
    }
    return if (failed) 1 else if (warned) 2 else 0;
}
