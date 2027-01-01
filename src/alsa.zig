// Copyright © 2026-2027 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// amixer alsactl - how loud a sound card is, and keeping that over a restart. Talks to the kernel (include/uapi/sound)
// without alsa-lib; of its configuration only the number of the default card is read.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const g = @import("getopt.zig");

const Str = []const u8;
const eql = std.mem.eql;

fn fmt(comptime f: Str, args: anytype) Str {
    return u.allocPrint(u.alloc, f, args) catch "";
}

// ---------------------------------------------------------------- the kernel's side
const Id = extern struct { numid: u32 = 0, iface: i32 = 0, device: u32 = 0, subdevice: u32 = 0, name: [44]u8 = @splat(0), index: u32 = 0 };
const CardInfo = extern struct { card: i32, pad: i32, id: [16]u8, driver: [16]u8, name: [32]u8, longname: [80]u8, reserved: [16]u8, mixername: [80]u8, components: [128]u8 };
const List = extern struct { offset: u32 = 0, space: u32 = 0, used: u32 = 0, count: u32 = 0, pids: ?[*]Id = null, reserved: [50]u8 = @splat(0) };
const Info = extern struct {
    id: Id = .{},
    type: i32 = 0,
    access: u32 = 0,
    count: u32 = 0,
    owner: i32 = 0,
    value: extern union { integer: extern struct { min: c_long, max: c_long, step: c_long }, integer64: extern struct { min: i64, max: i64, step: i64 }, enumerated: extern struct { items: u32, item: u32, name: [64]u8 }, all: [128]u8 align(8) } = .{ .all = @splat(0) },
    reserved: [64]u8 = @splat(0),
};
const Value = extern struct {
    id: Id = .{},
    indirect: u32 = 0,
    value: extern union { integer: [128]c_long, integer64: [64]i64, item: [128]u32, all: [128 * @sizeOf(c_long)]u8 align(8) } = .{ .all = @splat(0) },
    reserved: [128]u8 = @splat(0),
};
const Tlv = extern struct { numid: u32, length: u32, data: [256]u32 };

fn io(dir: u32, nr: u32, size: usize) u32 {
    return dir << 30 | @as(u32, @intCast(size)) << 16 | 'U' << 8 | nr;
}
const CARD_INFO = io(2, 0x01, @sizeOf(CardInfo));
const ELEM_LIST = io(3, 0x10, @sizeOf(List));
const ELEM_INFO = io(3, 0x11, @sizeOf(Info));
const ELEM_READ = io(3, 0x12, @sizeOf(Value));
const ELEM_WRITE = io(3, 0x13, @sizeOf(Value));
const TLV_READ = io(3, 0x1a, 8);

const MIXER = 2;
const ifaces = [_]Str{ "CARD", "HWDEP", "MIXER", "PCM", "RAWMIDI", "TIMER", "SEQUENCER" };
const BOOLEAN = 1;
const INTEGER = 2;
const ENUMERATED = 3;
const INTEGER64 = 6;
const READ = 1;
const WRITE = 2;
const HAS_TLV = 1 << 4;
const INACTIVE = 1 << 8;

const Card = struct {
    fd: i32,
    info: CardInfo,

    fn open(n: u32) ?Card {
        const fd = u.open(u.zstr(fmt("/dev/snd/controlC{d}", .{n})), .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (!u.ok(fd)) return null;
        var c = Card{ .fd = @intCast(fd), .info = undefined };
        if (c.ask(CARD_INFO, &c.info)) return c;
        c.close();
        return null;
    }
    fn close(c: Card) void {
        _ = linux.close(c.fd);
    }
    fn ask(c: Card, what: u32, p: anytype) bool {
        return u.ok(linux.ioctl(c.fd, what, @intFromPtr(p)));
    }
    fn id(c: *const Card) Str {
        return std.mem.sliceTo(&c.info.id, 0);
    }
    /// Everything there is to set or read, in the order of the kernel.
    fn elements(c: Card) []Info {
        var l = List{};
        if (!c.ask(ELEM_LIST, &l) or l.count == 0) return &.{};
        const ids = u.alloc.alloc(Id, l.count) catch return &.{};
        l = .{ .space = l.count, .pids = ids.ptr };
        if (!c.ask(ELEM_LIST, &l)) return &.{};
        const all = u.alloc.alloc(Info, l.used) catch return &.{};
        var n: usize = 0;
        for (ids[0..l.used]) |i| {
            all[n] = .{ .id = i };
            if (c.ask(ELEM_INFO, &all[n])) n += 1;
        }
        return all[0..n];
    }
    fn read(c: Card, i: *const Info) ?Value {
        var v = Value{ .id = i.id };
        return if (i.access & READ != 0 and c.ask(ELEM_READ, &v)) v else null;
    }
    fn write(c: Card, v: *Value) bool {
        return c.ask(ELEM_WRITE, v);
    }
    fn itemName(c: Card, i: *const Info, item: u32) Str {
        var x = Info{ .id = i.id };
        x.value.enumerated.item = item;
        if (!c.ask(ELEM_INFO, &x)) return "";
        return u.alloc.dupe(u8, std.mem.sliceTo(&x.value.enumerated.name, 0)) catch "";
    }
};

/// A card by number or name.
fn cardNumber(s: Str) ?u32 {
    const t = if (std.mem.startsWith(u8, s, "hw:")) s[3..] else s;
    const name = if (std.mem.startsWith(u8, t, "CARD=")) t[5..] else t;
    if (std.fmt.parseInt(u32, name, 10) catch null) |n| return if (n < 32) n else null;
    for (0..32) |n| {
        var f = readFile(fmt("/proc/asound/card{d}/id", .{n})) orelse continue;
        f = std.mem.trim(u8, f, " \n");
        if (eql(u8, f, name)) return @intCast(n);
    }
    return null;
}
fn readFile(path: Str) ?Str {
    const fd = u.open(u.zstr(path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (!u.ok(fd)) return null;
    defer _ = linux.close(@intCast(fd));
    var all = u.Vec(u8).init(u.alloc);
    var b: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(@intCast(fd), &b, b.len);
        if (!u.ok(n)) return null;
        if (n == 0) return all.items;
        all.pushSlice(b[0..n]);
    }
}
/// "defaults.ctl.card 1" in the files alsa-lib reads; the last one counts.
fn defaultIn(path: Str, to: *?u32) void {
    const t = readFile(path) orelse return;
    var lines = std.mem.splitScalar(u8, t, '\n');
    while (lines.next()) |line| {
        const l = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, l, "defaults.ctl.")) continue;
        var w = std.mem.tokenizeAny(u8, l["defaults.ctl.".len..], " \t=\";!");
        if (!eql(u8, w.next() orelse continue, "card")) continue;
        if (cardNumber(w.next() orelse continue)) |n| to.* = n;
    }
}
fn defaultCard() u32 {
    for ([_]Str{ "ALSA_CTL_CARD", "ALSA_CARD" }) |v| if (u.getEnv(v)) |s| if (cardNumber(s)) |n| return n;
    var n: ?u32 = null;
    for ([_]Str{ "/var/lib/alsa/conf.d", "/usr/etc/alsa/conf.d", "/etc/alsa/conf.d" }) |d| {
        var ents = u.Vec(u.DirEnt).init(u.alloc);
        if (!u.listDir(d, &ents)) continue;
        for (ents.items) |e| if (std.mem.endsWith(u8, e.name, ".conf")) defaultIn(fmt("{s}/{s}", .{ d, e.name }), &n);
    }
    defaultIn("/etc/asound.conf", &n);
    if (u.getEnv("HOME")) |h| {
        defaultIn(fmt("{s}/.asoundrc", .{h}), &n);
        defaultIn(fmt("{s}/.config/alsa/asoundrc", .{h}), &n);
    }
    return n orelse 0;
}

// ---------------------------------------------------------------- levels
const MUTED: i64 = -9999999; // hundredths of a decibel
fn decibelIn(t: []const u32, raw: i64, min: i64, max: i64) ?i64 {
    if (t.len < 2 or t[1] / 4 > t.len - 2) return null;
    const d = t[2..][0 .. t[1] / 4];
    switch (t[0]) {
        0 => { // several, one after the other
            var at: usize = 0;
            while (at + 2 <= d.len) : (at += 2 + d[at + 1] / 4) {
                if (d[at + 1] / 4 > d.len - at - 2) return null;
                if (decibelIn(d[at..], raw, min, max)) |x| return x;
            }
            return null;
        },
        1 => {
            if (d.len < 2) return null;
            if (d[1] & 0x10000 != 0 and raw <= min) return MUTED;
            return @as(i32, @bitCast(d[0])) + (raw - min) * (d[1] & 0xffff);
        },
        3 => { // another scale for each part of the way
            var at: usize = 0;
            while (at + 4 <= d.len) : (at += 4 + d[at + 3] / 4) {
                const a: i32 = @bitCast(d[at]);
                const b: i32 = @bitCast(d[at + 1]);
                if (d[at + 3] / 4 > d.len - at - 4) return null;
                if (raw >= a and raw <= b) return decibelIn(d[at + 2 ..], raw, a, b);
            }
            return null;
        },
        4, 5 => {
            if (d.len < 2 or max <= min) return null;
            if (t[0] == 5 and raw <= min) return MUTED;
            const a: i64 = @as(i32, @bitCast(d[0]));
            const b: i64 = @as(i32, @bitCast(d[1]));
            return a + @divTrunc((b - a) * (raw - min), max - min);
        },
        else => return null,
    }
}
const Level = struct {
    info: Info,
    min: i64,
    max: i64,
    tlv: ?*Tlv = null,

    fn of(c: Card, i: Info) Level {
        var l = Level{ .info = i, .min = i.value.integer.min, .max = i.value.integer.max };
        if (i.access & HAS_TLV != 0) if (u.alloc.create(Tlv) catch null) |t| {
            t.* = .{ .numid = i.id.numid, .length = @sizeOf(@TypeOf(t.data)), .data = @splat(0) };
            if (c.ask(TLV_READ, t)) l.tlv = t;
            const top = l.decibel(l.max);
            if (top == null or top.? == MUTED or top.? <= (l.decibel(l.min) orelse 0)) l.tlv = null;
        };
        return l;
    }
    fn decibel(l: Level, raw: i64) ?i64 {
        return decibelIn(&(l.tlv orelse return null).data, raw, l.min, l.max);
    }
    /// The step whose loudness is nearest.
    fn fromDecibel(l: Level, db: f64) i64 {
        var lo = l.min;
        var hi = l.max;
        while (lo < hi) {
            const mid = lo + @divTrunc(hi - lo, 2);
            if (@as(f64, @floatFromInt(l.decibel(mid) orelse return mid)) < db) lo = mid + 1 else hi = mid;
        }
        if (lo > l.min) if (l.decibel(lo - 1)) |below| {
            const above: f64 = @floatFromInt(l.decibel(lo) orelse return lo);
            if (below != MUTED and @abs(@as(f64, @floatFromInt(below)) - db) <= @abs(above - db)) return lo - 1;
        };
        return lo;
    }
    /// Quiet to loud as 0 to 1, as the ear has it (alsamixer, amixer -M) or as the card counts.
    fn place(l: Level, raw: i64, ear: bool) f64 {
        const plain = @as(f64, @floatFromInt(raw - l.min)) / @as(f64, @floatFromInt(@max(l.max - l.min, 1)));
        if (!ear) return plain;
        const top = l.decibel(l.max) orelse return plain;
        const low = l.decibel(l.min) orelse return plain;
        const now = l.decibel(raw) orelse return plain;
        if (low != MUTED and top - low <= 2400) return @as(f64, @floatFromInt(now - low)) / @as(f64, @floatFromInt(top - low));
        const x = ratio(now, top);
        if (low == MUTED) return x;
        const least = ratio(low, top);
        return (x - least) / (1 - least);
    }
    fn at(l: Level, where: f64, ear: bool) i64 {
        const x = std.math.clamp(where, 0, 1);
        const plain = l.min + @as(i64, @intFromFloat(@round(x * @as(f64, @floatFromInt(l.max - l.min)))));
        if (!ear or x == 0) return plain;
        const top = l.decibel(l.max) orelse return plain;
        const low = l.decibel(l.min) orelse return plain;
        if (low != MUTED and top - low <= 2400) return l.fromDecibel(@as(f64, @floatFromInt(low)) + x * @as(f64, @floatFromInt(top - low)));
        const least: f64 = if (low == MUTED) 0 else ratio(low, top);
        return l.fromDecibel(6000 * std.math.log10(x * (1 - least) + least) + @as(f64, @floatFromInt(top)));
    }
};
fn ratio(db: i64, top: i64) f64 {
    return if (db == MUTED) 0 else std.math.pow(f64, 10, @as(f64, @floatFromInt(db - top)) / 6000);
}

// ---------------------------------------------------------------- simple controls: volume and switch of the same name
const Way = enum { playback, capture, both };
const ways = [_]Way{ .playback, .capture, .both };
const Simple = struct { name: Str, index: u32, volume: [3]?Level = @splat(null), sw: [3]?Info = @splat(null) };
const endings = [_]struct { end: Str, way: Way, volume: bool }{
    .{ .end = " Playback Volume", .way = .playback, .volume = true }, .{ .end = " Playback Switch", .way = .playback, .volume = false },
    .{ .end = " Capture Volume", .way = .capture, .volume = true },   .{ .end = " Capture Switch", .way = .capture, .volume = false },
    .{ .end = " Volume", .way = .both, .volume = true },              .{ .end = " Switch", .way = .both, .volume = false },
};
fn simples(c: Card) []Simple {
    var all = u.Vec(Simple).init(u.alloc);
    for (c.elements()) |i| {
        const full = std.mem.sliceTo(&i.id.name, 0);
        if (i.id.iface != MIXER or i.id.device != 0 or i.access & INACTIVE != 0) continue;
        for (endings) |e| {
            // "Capture Volume" belongs to a control called Capture
            const name = if (std.mem.endsWith(u8, full, e.end)) full[0 .. full.len - e.end.len] else if (e.way != .both and eql(u8, full, e.end[1..])) full[0 .. full.len - 7] else continue;
            const wanted: i32 = if (e.volume) INTEGER else BOOLEAN;
            if (i.type != wanted or i.count == 0 or i.count > 128 or name.len == 0) break;
            const s: *Simple = for (all.items) |*s| {
                if (s.index == i.id.index and eql(u8, s.name, name)) break s;
            } else blk: {
                all.push(.{ .name = u.alloc.dupe(u8, name) catch "", .index = i.id.index });
                break :blk &all.items[all.items.len - 1];
            };
            if (e.volume) s.volume[@intFromEnum(e.way)] = Level.of(c, i) else s.sw[@intFromEnum(e.way)] = i;
            break;
        }
    }
    return all.items;
}
/// NAME, NAME,INDEX or 'NAME',INDEX
fn findSimple(all: []Simple, text: Str) ?*Simple {
    var name = text;
    var index: u32 = 0;
    if (std.mem.findScalarLast(u8, text, ',')) |k| if (std.fmt.parseInt(u32, text[k + 1 ..], 10) catch null) |n| {
        name = text[0..k];
        index = n;
    };
    name = std.mem.trim(u8, name, "'\" ");
    for (all) |*s| if (s.index == index and eql(u8, s.name, name)) return s;
    return null;
}

const speakers = [_]Str{ "Front Left", "Front Right", "Rear Left", "Rear Right", "Front Center", "Woofer", "Side Left", "Side Right", "Rear Center" };
fn channel(n: usize, count: usize) Str {
    return if (count == 1) "Mono" else if (n < speakers.len) speakers[n] else "?";
}
fn title(s: *const Simple) void {
    u.outf("Simple mixer control '{s}',{d}\n", .{ s.name, s.index });
}
fn show(c: Card, s: *const Simple, ear: bool) void {
    title(s);
    u.out("  Capabilities:");
    for (ways, [_]Str{ "p", "c", "" }) |w, l| {
        const k = @intFromEnum(w);
        if (s.volume[k] != null) u.outf(" {s}volume", .{l});
        if (s.volume[k]) |v| if (v.info.count == 1) u.outf(" {s}volume-joined", .{l});
        if (s.sw[k] != null) u.outf(" {s}switch", .{l});
        if (s.sw[k]) |v| if (v.count == 1) u.outf(" {s}switch-joined", .{l});
    }
    u.out("\n");
    const labels = [_]Str{ "Playback ", "Capture ", "" };
    var most: usize = 1;
    for (ways, labels) |w, l| {
        const k = @intFromEnum(w);
        var n: usize = 0;
        if (s.volume[k]) |v| n = v.info.count;
        if (s.sw[k]) |v| n = @max(n, v.count);
        if (n == 0) continue;
        most = @max(most, n);
        u.outf("  {s}channels: ", .{if (l.len > 0) l else "Playback "});
        for (0..@min(n, speakers.len)) |i| u.outf("{s}{s}", .{ if (i > 0) " - " else "", channel(i, n) });
        u.out("\n");
    }
    var first = true;
    for (ways, labels) |w, l| if (s.volume[@intFromEnum(w)]) |v| {
        u.outf("{s}{s}{d} - {d}", .{ if (first) "  Limits: " else " ", l, v.min, v.max });
        first = false;
    };
    if (!first) u.out("\n");
    if (most > 1) u.out("  Mono:\n");
    for (0..@min(most, speakers.len)) |i| {
        u.outf("  {s}:", .{channel(i, most)});
        for (ways, labels) |w, l| {
            const k = @intFromEnum(w);
            if (s.volume[k] == null and s.sw[k] == null) continue;
            if (l.len > 0) u.outf(" {s}", .{l[0 .. l.len - 1]});
            if (s.volume[k]) |v| if (c.read(&v.info)) |x| {
                const raw: i64 = x.value.integer[@min(i, v.info.count - 1)];
                u.outf(" {d} [{d}%]", .{ raw, @as(i64, @intFromFloat(@round(v.place(raw, ear) * 100))) });
                if (v.decibel(raw)) |db| u.outf(" [{s}{d}.{d:0>2}dB]", .{ if (db < 0) "-" else "", @abs(db) / 100, @abs(db) % 100 });
            };
            if (s.sw[k]) |v| if (c.read(&v)) |x| u.outf(" [{s}]", .{if (x.value.integer[@min(i, v.count - 1)] != 0) "on" else "off"});
        }
        u.out("\n");
    }
}

const Change = struct { value: f64, unit: enum { raw, percent, decibel }, sign: i2 };
fn parseChange(s: Str) ?Change {
    var t = s;
    var c = Change{ .value = 0, .unit = .raw, .sign = 0 };
    if (t.len > 1 and (t[t.len - 1] == '+' or t[t.len - 1] == '-')) {
        c.sign = if (t[t.len - 1] == '+') 1 else -1;
        t = t[0 .. t.len - 1];
    }
    if (std.mem.endsWith(u8, t, "%")) {
        c.unit = .percent;
        t = t[0 .. t.len - 1];
    } else if (t.len > 2 and std.ascii.eqlIgnoreCase(t[t.len - 2 ..], "dB")) {
        c.unit = .decibel;
        t = t[0 .. t.len - 2];
    }
    if (t.len == 0 or !(std.ascii.isDigit(t[0]) or t[0] == '-')) return null;
    for (t[1..]) |x| if (!std.ascii.isDigit(x) and x != '.') return null;
    c.value = std.fmt.parseFloat(f64, t) catch return null;
    return c;
}
fn changed(l: Level, now: i64, c: Change, ear: bool) ?i64 {
    const d = c.value * @as(f64, if (c.sign < 0) -1 else 1);
    const to = switch (c.unit) {
        .raw => (if (c.sign != 0) now else 0) + @as(i64, @intFromFloat(@round(std.math.clamp(d, -1e9, 1e9)))),
        .percent => blk: {
            const to = l.at((if (c.sign != 0) l.place(now, ear) else 0) + d / 100, ear);
            break :blk if (c.sign != 0 and to == now and c.value > 0) now + c.sign else to; // a small step is a step
        },
        .decibel => l.fromDecibel((if (c.sign != 0) @as(f64, @floatFromInt(l.decibel(now) orelse return null)) else if (l.tlv == null) return null else 0) + d * 100),
    };
    return std.math.clamp(to, l.min, l.max);
}
/// What sset was given after the name; false if a word is not understood.
fn setSimple(c: Card, s: *const Simple, words: []const Str, ear: bool) bool {
    var on = [_]bool{ true, true, true };
    var fine = true;
    for (words) |w| {
        if (eql(u8, w, "playback")) {
            on = .{ true, false, true };
        } else if (eql(u8, w, "capture")) {
            on = .{ false, true, true };
        } else if (for ([_]Str{ "mute", "off", "unmute", "on", "toggle", "cap", "nocap" }) |x| {
            if (eql(u8, x, w)) break true;
        } else false) {
            const for_capture = std.mem.endsWith(u8, w, "cap");
            for (ways) |way| {
                const k = @intFromEnum(way);
                // the word mute is about what is heard, cap about what is recorded
                if (!on[k] or (way == .capture) != (for_capture or (!on[0] and way == .capture))) continue;
                const i = s.sw[k] orelse continue;
                var v = c.read(&i) orelse return false;
                for (v.value.integer[0..i.count]) |*x| x.* = if (eql(u8, w, "toggle")) @intFromBool(x.* == 0) else @intFromBool(eql(u8, w, "unmute") or eql(u8, w, "on") or eql(u8, w, "cap"));
                fine = c.write(&v) and fine;
            }
        } else {
            for (ways) |way| {
                const l = (if (on[@intFromEnum(way)]) s.volume[@intFromEnum(way)] else null) orelse {
                    var parts = std.mem.splitScalar(u8, w, ',');
                    while (parts.next()) |p| if (parseChange(p) == null) return false;
                    continue;
                };
                var v = c.read(&l.info) orelse return false;
                var parts = std.mem.splitScalar(u8, w, ',');
                var ch: ?Change = null;
                for (v.value.integer[0..l.info.count]) |*x| {
                    if (parts.next()) |p| ch = parseChange(p) orelse return false;
                    x.* = @intCast(changed(l, x.*, ch.?, ear) orelse return false);
                }
                fine = c.write(&v) and fine;
            }
        }
    }
    return fine;
}

const amixer_help =
    "Usage: amixer <options> [command]\n\nAvailable options:\n  -h,--help       this help\n  -c,--card N     select the card\n  -D,--device N   select the device (default or hw:N)\n" ++
    "  -q,--quiet      be quiet\n  -M,--mapped-volume   use the mapped volume\n  -R,--raw-volume      use the raw volume (default)\n\n" ++
    "Available commands:\n  scontrols       show all mixer simple controls\n  scontents       show contents of all mixer simple controls (default command)\n" ++
    "  sset sID P      set contents for one mixer simple control\n  sget sID        get contents for one mixer simple control\n\n" ++
    "P: N, N%, NdB, each also with + or - behind, one for each channel with commas; mute unmute toggle cap nocap; playback or capture before them\n";

pub fn amixer(args: []const Str) u8 {
    var card: ?u32 = null;
    var ear = false;
    var quiet = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        const a = args[i];
        if (eql(u8, a, "-h") or eql(u8, a, "--help")) {
            u.out(amixer_help);
            return 0;
        } else if (eql(u8, a, "-M") or eql(u8, a, "--mapped-volume")) {
            ear = true;
        } else if (eql(u8, a, "-R") or eql(u8, a, "--raw-volume")) {
            ear = false;
        } else if (eql(u8, a, "-q") or eql(u8, a, "--quiet")) {
            quiet = true;
        } else if (std.mem.startsWith(u8, a, "-c") or std.mem.startsWith(u8, a, "-D") or eql(u8, a, "--card") or eql(u8, a, "--device")) {
            const joined = a.len > 2 and a[1] != '-';
            if (!joined) i += 1;
            if (i >= args.len) return complain("option {s} needs a value", .{a});
            const v = if (joined) a[2..] else args[i];
            if (!eql(u8, v, "default")) card = cardNumber(v) orelse return complain("Invalid card number '{s}'.", .{v});
        } else return complain("Invalid switch or option -{s} needs an argument.", .{a[1..]});
    }
    const rest = args[@min(i, args.len)..];
    const what: Str = if (rest.len > 0) rest[0] else "scontents";
    const get = eql(u8, what, "sget") or eql(u8, what, "get");
    const set = eql(u8, what, "sset") or eql(u8, what, "set");
    const names = eql(u8, what, "scontrols") or eql(u8, what, "simple");
    if (!get and !set and !names and !eql(u8, what, "scontents")) return complain("Unknown command '{s}'...", .{what});
    if ((get or set) and rest.len < 2) return complain("Specify a simple control identifier: 'name',index", .{});
    const n = card orelse defaultCard();
    const c = Card.open(n) orelse return complain("Mixer attach hw:{d} error: No such file or directory", .{n});
    defer c.close();
    const all = simples(c);
    if (!get and !set) {
        for (all) |*s| if (names) title(s) else show(c, s, ear);
        return 0;
    }
    const s = findSimple(all, rest[1]) orelse return complain("Unable to find simple control '{s}',0", .{std.mem.trim(u8, rest[1], "'\"")});
    if (set and !setSimple(c, s, rest[2..], ear)) return complain("Invalid command!", .{});
    if (!quiet) show(c, s, ear);
    return 0;
}
fn complain(comptime f: Str, args: anytype) u8 {
    u.err(fmt("amixer: " ++ f ++ "\n", args));
    return 1;
}

// ---------------------------------------------------------------- alsactl
const state_file = "/var/lib/alsa/asound.state";

/// Every card starts silent: open what is heard, the main control at a moderate level, the others as loud as what is played.
fn initCard(c: Card) void {
    const main = [_]Str{ "Master", "PCM", "Speaker", "Headset", "Headphone", "Digital", "Front" };
    const more = [_]Str{ "Surround", "Center", "LFE", "Side", "Line Out", "Bass Speaker", "Speaker+LO", "Wave", "DAC" };
    const all = simples(c);
    // The one that decides how loud it is. A card for USB may call its only control by its own name.
    var first: ?*const Simple = null;
    for (main) |m| {
        for (all) |*s| if (first == null and s.index == 0 and s.volume[0] != null and eql(u8, s.name, m)) {
            first = s;
        };
    }
    if (first == null) for (all) |*s| if (first == null and s.volume[0] != null) {
        first = s;
    };
    for (all) |*s| {
        if (s != first and for (main ++ more) |m| {
            if (eql(u8, s.name, m)) break false;
        } else true) continue;
        for ([_]usize{ 0, 2 }) |k| {
            if (s.volume[k]) |l| {
                var to = if (s == first) l.min + @divTrunc(l.max - l.min, 2) else l.max;
                if (l.tlv != null) to = l.fromDecibel(if (s == first) -2000 else 0);
                var v = Value{ .id = l.info.id };
                for (v.value.integer[0..l.info.count]) |*x| x.* = @intCast(to);
                _ = c.write(&v);
            }
            if (s.sw[k]) |i| {
                var v = Value{ .id = i.id };
                for (v.value.integer[0..i.count]) |*x| x.* = 1;
                _ = c.write(&v);
            }
        }
    }
}

fn quoted(s: Str) Str {
    for (s) |x| if (!std.ascii.isAlphanumeric(x) and x != '_' and x != '-') return fmt("'{s}'", .{s});
    return if (s.len == 0) "''" else s;
}
fn stateOf(c: Card, to: *u.Vec(u8)) void {
    to.pushSlice(fmt("state.{s} {{\n", .{c.id()}));
    for (c.elements()) |i| {
        if (i.access & (READ | WRITE) != READ | WRITE or i.access & INACTIVE != 0 or i.id.iface < 0 or i.id.iface >= ifaces.len) continue;
        if (i.type != BOOLEAN and i.type != INTEGER and i.type != ENUMERATED and i.type != INTEGER64) continue;
        const name = std.mem.sliceTo(&i.id.name, 0);
        if (std.mem.findAny(u8, name, "'\n") != null) continue;
        const v = c.read(&i) orelse continue;
        to.pushSlice(fmt("\tcontrol.{d} {{\n\t\tiface {s}\n", .{ i.id.numid, ifaces[@intCast(i.id.iface)] }));
        if (i.id.device != 0) to.pushSlice(fmt("\t\tdevice {d}\n", .{i.id.device}));
        if (i.id.subdevice != 0) to.pushSlice(fmt("\t\tsubdevice {d}\n", .{i.id.subdevice}));
        to.pushSlice(fmt("\t\tname '{s}'\n", .{name}));
        if (i.id.index != 0) to.pushSlice(fmt("\t\tindex {d}\n", .{i.id.index}));
        for (0..@min(i.count, if (i.type == INTEGER64) @as(usize, 64) else 128)) |k| {
            to.pushSlice(if (i.count == 1) "\t\tvalue " else fmt("\t\tvalue.{d} ", .{k}));
            to.pushSlice(switch (i.type) {
                BOOLEAN => if (v.value.integer[k] != 0) "true" else "false",
                INTEGER => fmt("{d}", .{v.value.integer[k]}),
                INTEGER64 => fmt("{d}", .{v.value.integer64[k]}),
                else => quoted(c.itemName(&i, v.value.item[k])),
            });
            to.push('\n');
        }
        to.pushSlice(fmt("\t\tcomment {{\n\t\t\taccess 'read write'\n\t\t\ttype {s}\n\t\t\tcount {d}\n\t\t}}\n\t}}\n", .{ switch (i.type) {
            BOOLEAN => @as(Str, "BOOLEAN"),
            INTEGER => "INTEGER",
            INTEGER64 => "INTEGER64",
            else => "ENUMERATED",
        }, i.count }));
    }
    to.pushSlice("}\n");
}
/// The part of the file about one card, from "state.ID {" to the "}" at the start of a line.
fn blockOf(text: Str, from: usize) ?struct { id: Str, start: usize, end: usize } {
    var at = from;
    while (at < text.len) {
        const line_end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        const l = text[at..line_end];
        if (std.mem.startsWith(u8, l, "state.") and std.mem.endsWith(u8, std.mem.trimEnd(u8, l, " \r"), "{")) {
            const end = (std.mem.findPos(u8, text, at, "\n}") orelse return null) + 2;
            return .{ .id = std.mem.trim(u8, std.mem.trimEnd(u8, l["state.".len..], " \r{"), "'\""), .start = at, .end = @min(end + 1, text.len) };
        }
        at = line_end + 1;
    }
    return null;
}
fn restoreCard(c: Card, text: Str) bool {
    const all = c.elements();
    var lines = std.mem.splitScalar(u8, text, '\n');
    var depth: usize = 0;
    var id = Id{};
    var values: [128]Str = undefined;
    var n: usize = 0;
    var fine = true;
    while (lines.next()) |line| {
        const l = std.mem.trim(u8, line, " \t\r");
        if (std.mem.endsWith(u8, l, "{")) {
            depth += 1;
            if (depth == 2) {
                id = .{ .iface = MIXER };
                n = 0;
            }
            continue;
        }
        if (eql(u8, l, "}")) {
            if (depth == 2) fine = restoreOne(c, all, &id, values[0..n]) and fine;
            depth -|= 1;
            continue;
        }
        if (depth != 2) continue;
        const k = std.mem.findAny(u8, l, " \t") orelse continue;
        const key = l[0..k];
        const v = std.mem.trim(u8, std.mem.trim(u8, l[k..], " \t"), "'\"");
        if (eql(u8, key, "iface")) {
            id.iface = for (ifaces, 0..) |x, i| {
                if (eql(u8, x, v)) break @intCast(i);
            } else -1;
        } else if (eql(u8, key, "name")) {
            if (v.len < id.name.len) @memcpy(id.name[0..v.len], v);
        } else if (eql(u8, key, "index")) {
            id.index = std.fmt.parseInt(u32, v, 10) catch 0;
        } else if (eql(u8, key, "device")) {
            id.device = std.fmt.parseInt(u32, v, 10) catch 0;
        } else if (eql(u8, key, "subdevice")) {
            id.subdevice = std.fmt.parseInt(u32, v, 10) catch 0;
        } else if (eql(u8, key, "value")) {
            values[0] = v;
            n = 1;
        } else if (std.mem.startsWith(u8, key, "value.")) {
            const at = std.fmt.parseInt(usize, key[6..], 10) catch continue;
            if (at != n or at >= values.len) continue;
            values[at] = v;
            n = at + 1;
        }
    }
    return fine;
}
fn restoreOne(c: Card, all: []const Info, id: *const Id, values: []const Str) bool {
    const i = for (all) |*i| {
        if (i.id.iface == id.iface and i.id.index == id.index and i.id.device == id.device and i.id.subdevice == id.subdevice and eql(u8, &i.id.name, &id.name)) break i;
    } else return true; // the driver has changed: nothing to set
    if (i.access & WRITE == 0 or i.access & INACTIVE != 0 or values.len != i.count) return true;
    var v = Value{ .id = i.id };
    for (values, 0..) |t, k| switch (i.type) {
        BOOLEAN => v.value.integer[k] = @intFromBool(eql(u8, t, "true") or eql(u8, t, "on") or eql(u8, t, "1")),
        INTEGER => v.value.integer[k] = std.math.clamp(std.fmt.parseInt(c_long, t, 10) catch return false, i.value.integer.min, @max(i.value.integer.min, i.value.integer.max)),
        INTEGER64 => if (k < 64) {
            v.value.integer64[k] = std.fmt.parseInt(i64, t, 10) catch return false;
        },
        ENUMERATED => v.value.item[k] = for (0..i.value.enumerated.items) |x| {
            if (eql(u8, c.itemName(i, @intCast(x)), t)) break @intCast(x);
        } else std.fmt.parseInt(u32, t, 10) catch return false,
        else => return true,
    };
    return c.write(&v);
}

const alsactl_help =
    "Usage: alsactl <options> command\n\nAvailable options:\n  -h,--help        this help\n  -f,--file #      configuration file (default " ++ state_file ++ ")\n" ++
    "  -F,--force       try to restore the matching controls as much as possible (always done)\n  -I,--no-init-fallback  don't initialize even if restore fails\n\n" ++
    "Available commands:\n  store   [<card>] save current driver setup for one or each soundcards to configuration file\n" ++
    "  restore [<card>] load current driver setup for one or each soundcards from configuration file\n" ++
    "  init    [<card>] initialize driver to a default state\n";

pub fn alsactl(args: []const Str) u8 {
    const opts = [_]g.Opt{
        .{ .name = "help", .key = 'h' },   .{ .name = "file", .key = 'f', .arg = .req }, .{ .name = "force", .key = 'F' }, .{ .name = "no-init-fallback", .key = 'I' },
        .{ .name = "ignore", .key = 'g' },
    };
    var p = g.Parser.init("alsactl", args, &opts);
    var file: Str = state_file;
    var fall_back = true;
    var ignore = false;
    while (p.next() catch return 1) |it| switch (it.key) {
        'h' => {
            u.out(alsactl_help);
            return 0;
        },
        'f' => file = it.val.?,
        'I' => fall_back = false,
        'g' => ignore = true,
        else => {},
    };
    const rest = p.operands.items;
    const what: Str = if (rest.len > 0) rest[0] else "";
    const store = eql(u8, what, "store");
    const restore = eql(u8, what, "restore");
    if (!store and !restore and !eql(u8, what, "init")) {
        u.err(if (what.len == 0) "alsactl: Specify command...\n" else fmt("alsactl: Unknown command '{s}'...\n", .{what}));
        return 1;
    }
    var only: ?u32 = null;
    if (rest.len > 1) only = cardNumber(rest[1]) orelse {
        u.err(fmt("alsactl: Cannot find soundcard '{s}'...\n", .{rest[1]}));
        return 19;
    };
    const old = (if (restore or store) readFile(file) else null) orelse "";
    var new = u.Vec(u8).init(u.alloc);
    var ids = u.Vec(Str).init(u.alloc);
    var rc: u8 = 0;
    for (0..32) |n| {
        if (only) |o| if (o != n) continue;
        const c = Card.open(@intCast(n)) orelse continue;
        defer c.close();
        const id = u.alloc.dupe(u8, c.id()) catch continue;
        ids.push(id);
        if (store) {
            stateOf(c, &new);
            continue;
        }
        if (restore) {
            var at: usize = 0;
            const kept: ?Str = while (blockOf(old, at)) |b| : (at = b.end) {
                if (eql(u8, b.id, id)) break old[b.start..b.end];
            } else null;
            if (kept) |t| {
                if (!restoreCard(c, t)) rc = 1;
                continue;
            }
            if (!fall_back) {
                u.err(fmt("alsactl: No state is present for card {s}\n", .{id}));
                rc = 1;
                continue;
            }
        }
        initCard(c);
    }
    if (ids.items.len == 0) {
        if (ignore) return 0;
        u.err("alsactl: No soundcards found...\n");
        return 19;
    }
    if (!store) return rc;
    // Cards that are not plugged in keep what they had.
    var at: usize = 0;
    while (blockOf(old, at)) |b| : (at = b.end) {
        for (ids.items) |x| {
            if (eql(u8, x, b.id)) break;
        } else new.pushSlice(old[b.start..b.end]);
    }
    if (eql(u8, file, "-")) {
        u.out(new.items);
        return 0;
    }
    if (eql(u8, file, state_file)) _ = linux.mkdirat(linux.AT.FDCWD, u.zstr("/var/lib/alsa"), 0o755);
    const tmp = u.zstr(fmt("{s}.new", .{file}));
    const fd = u.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    var fine = u.ok(fd);
    if (fine) {
        var left: Str = new.items;
        while (left.len > 0 and fine) {
            const k = linux.write(@intCast(fd), left.ptr, left.len);
            fine = u.ok(k) and k > 0;
            if (fine) left = left[k..];
        }
        fine = u.ok(linux.fsync(@intCast(fd))) and fine;
        fine = u.ok(linux.close(@intCast(fd))) and fine;
        fine = fine and u.ok(linux.renameat(linux.AT.FDCWD, tmp, linux.AT.FDCWD, u.zstr(file)));
        if (!fine) _ = linux.unlinkat(linux.AT.FDCWD, tmp, 0);
    }
    if (!fine) u.err(fmt("alsactl: Cannot write {s}\n", .{file}));
    return if (fine) 0 else 1;
}
