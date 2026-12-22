// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// DEFLATE decoder (RFC 1951) for gzip, unzip and curl. The caller pulls the output in chunks
// that point straight into the history window, so nothing is copied twice. After the last
// chunk the reader stands exactly behind the compressed data.
const std = @import("std");
const Reader = std.Io.Reader;

pub const Error = error{ EndOfStream, ReadFailed, Corrupt };

const history = 32768;
const chunk = 32768;
const slack = 258 + 16; // longest match, plus what a 16-byte copy may write past its end

/// Table entry: code length (0 = not in the table), extra bits, kind, literal or base value.
const Entry = packed struct(u32) {
    len: u4 = 0,
    extra: u4 = 0,
    kind: enum(u2) { literal, base, end, bad } = .literal,
    pad: u6 = 0,
    value: u16 = 0,
};

fn litEntry(sym: usize) Entry {
    if (sym < 256) return .{ .value = @intCast(sym) };
    if (sym == 256) return .{ .kind = .end };
    if (sym > 285) return .{ .kind = .bad };
    if (sym == 285) return .{ .kind = .base, .value = 258 };
    const n = sym - 257;
    if (n < 8) return .{ .kind = .base, .value = @intCast(3 + n) };
    const extra: u4 = @intCast(n / 4 - 1);
    return .{ .kind = .base, .extra = extra, .value = @intCast(3 + ((4 + n % 4) << extra)) };
}
fn distEntry(sym: usize) Entry {
    if (sym > 29) return .{ .kind = .bad };
    if (sym < 4) return .{ .kind = .base, .value = @intCast(1 + sym) };
    const extra: u4 = @intCast(sym / 2 - 1);
    return .{ .kind = .base, .extra = extra, .value = @intCast(1 + ((2 + sym % 2) << extra)) };
}
fn plainEntry(sym: usize) Entry {
    return .{ .value = @intCast(sym) };
}

/// Codes of up to `bits` bits are looked up directly, longer (rare) ones are decoded
/// canonically, one bit at a time.
fn Huffman(comptime bits: u4, comptime max_symbols: usize, comptime entryOf: fn (usize) Entry) type {
    return struct {
        const Self = @This();
        table: [1 << bits]Entry,
        count: [16]u16,
        symbols: [max_symbols]u16, // ordered by code

        fn build(self: *Self, lengths: []const u8) Error!void {
            self.count = @splat(0);
            for (lengths) |l| self.count[l] += 1;
            self.count[0] = 0;
            var left: i32 = 1;
            var used: usize = 0;
            var offset: [16]u16 = undefined;
            var code: [16]u16 = undefined;
            var next: u32 = 0;
            for (1..16) |l| {
                left = left * 2 - self.count[l];
                if (left < 0) return error.Corrupt; // more codes than fit
                offset[l] = @intCast(used);
                used += self.count[l];
                next = (next + self.count[l - 1]) << 1;
                code[l] = @truncate(next);
            }
            // an incomplete set is only valid as "no code" or "one code of one bit"
            if (left > 0 and !(used == 0 or used == 1 and self.count[1] == 1)) return error.Corrupt;
            @memset(&self.table, .{});
            for (lengths, 0..) |l, sym| if (l != 0) {
                self.symbols[offset[l]] = @intCast(sym);
                offset[l] += 1;
                if (l <= bits) {
                    var e = entryOf(sym);
                    e.len = @intCast(l);
                    var at: usize = @bitReverse(code[l]) >> @intCast(16 - @as(u5, @intCast(l)));
                    while (at < self.table.len) : (at += @as(usize, 1) << @intCast(l)) self.table[at] = e;
                }
                code[l] +%= 1;
            };
        }

        inline fn decode(self: *const Self, window: u64) Entry {
            const e = self.table[@as(usize, @truncate(window)) & (self.table.len - 1)];
            return if (e.len != 0) e else self.decodeLong(window);
        }
        fn decodeLong(self: *const Self, window: u64) Entry {
            @branchHint(.cold);
            var code: u32 = 0;
            var first: u32 = 0;
            var index: u32 = 0;
            for (1..16) |l| {
                code |= @truncate((window >> @intCast(l - 1)) & 1);
                const n = self.count[l];
                if (code < first + n) {
                    var e = entryOf(self.symbols[index + code - first]);
                    e.len = @intCast(l);
                    return e;
                }
                index += n;
                first = (first + n) << 1;
                code <<= 1;
            }
            return .{ .kind = .bad, .len = 1 };
        }
    };
}

pub const Inflate = struct {
    in: *Reader, // needs a buffer of at least 8 bytes
    bits: u64 = 0,
    nbits: u8 = 0,
    input_ended: bool = false,
    state: enum { header, stored, codes, done } = .header,
    final: bool = false,
    stored: usize = 0, // left in the current stored block
    pos: usize = 0,
    failure: ?Error = null,
    lit: Huffman(10, 288, litEntry) = undefined,
    dist: Huffman(8, 32, distEntry) = undefined,
    out: [history + chunk + slack]u8 = undefined,

    /// Large (about 75 KiB): create it on the heap and initialise it in place.
    pub fn init(self: *Inflate, in: *Reader) void {
        self.in = in;
        self.bits = 0;
        self.nbits = 0;
        self.input_ended = false;
        self.state = .header;
        self.final = false;
        self.pos = 0;
        self.failure = null;
    }

    /// The next piece of output (valid until the next call), null at the end of the stream.
    /// Data decoded in front of an error is delivered before the error.
    pub fn next(self: *Inflate) Error!?[]const u8 {
        if (self.failure) |e| return e;
        if (self.pos >= history + chunk) {
            const from = self.pos - history;
            @memcpy(self.out[0..history], self.out[from..][0..history]);
            self.pos = history;
        }
        const start = self.pos;
        while (self.pos < history + chunk and self.state != .done) self.step() catch |e| {
            self.failure = e;
            if (self.pos == start) return e;
            break;
        };
        return if (self.pos == start) null else self.out[start..self.pos];
    }

    fn step(self: *Inflate) Error!void {
        switch (self.state) {
            .header => try self.blockHeader(),
            .stored => {
                const want = @min(self.stored, history + chunk - self.pos);
                const got = self.in.readSliceShort(self.out[self.pos..][0..want]) catch return error.ReadFailed;
                self.pos += got;
                self.stored -= got;
                if (got < want) return error.EndOfStream;
                if (self.stored == 0) self.endBlock();
            },
            .codes => try self.codes(),
            .done => {},
        }
    }

    fn endBlock(self: *Inflate) void {
        self.state = if (self.final) .done else .header;
        if (self.final) self.alignInput();
    }

    /// Hand whole unused bytes back to the reader. They are still in its buffer.
    fn unread(self: *Inflate) void {
        self.in.seek -= self.nbits / 8;
        self.nbits &= 7;
        self.bits &= (@as(u64, 1) << @intCast(self.nbits)) - 1;
    }
    fn alignInput(self: *Inflate) void {
        self.unread();
        self.bits = 0;
        self.nbits = 0;
    }

    /// At least 56 valid bits, or everything there is.
    inline fn refill(self: *Inflate) Error!void {
        const in = self.in;
        if (in.end - in.seek >= 8) {
            self.bits |= std.mem.readInt(u64, in.buffer[in.seek..][0..8], .little) << @intCast(self.nbits);
            in.seek += (63 - self.nbits) >> 3;
            self.nbits |= 56;
        } else try self.refillSlow();
    }
    fn refillSlow(self: *Inflate) Error!void {
        const in = self.in;
        if (!self.input_ended) {
            self.unread(); // fill() may move the buffer
            in.fill(8) catch |e| switch (e) {
                error.EndOfStream => self.input_ended = true,
                error.ReadFailed => return error.ReadFailed,
            };
        }
        self.bits &= (@as(u64, 1) << @intCast(self.nbits)) - 1;
        while (self.nbits < 56 and in.seek < in.end) {
            self.bits |= @as(u64, in.buffer[in.seek]) << @intCast(self.nbits);
            in.seek += 1;
            self.nbits += 8;
        }
    }

    inline fn drop(self: *Inflate, n: usize) Error!void {
        if (n > self.nbits) return error.EndOfStream;
        self.bits >>= @intCast(n);
        self.nbits -= @intCast(n);
    }
    inline fn take(self: *Inflate, n: u4) Error!usize {
        const v = self.bits & ((@as(u64, 1) << n) - 1);
        try self.drop(n);
        return @intCast(v);
    }

    fn blockHeader(self: *Inflate) Error!void {
        try self.refill();
        self.final = try self.take(1) != 0;
        switch (try self.take(2)) {
            0 => {
                self.alignInput();
                const h = self.in.takeArray(4) catch |e| return if (e == error.EndOfStream) error.EndOfStream else error.ReadFailed;
                const n = std.mem.readInt(u16, h[0..2], .little);
                if (n != ~std.mem.readInt(u16, h[2..4], .little)) return error.Corrupt;
                self.stored = n;
                self.state = .stored;
                if (n == 0) self.endBlock();
            },
            1 => {
                var lengths: [288]u8 = undefined;
                @memset(lengths[0..144], 8);
                @memset(lengths[144..256], 9);
                @memset(lengths[256..280], 7);
                @memset(lengths[280..], 8);
                try self.lit.build(&lengths);
                try self.dist.build(&@as([32]u8, @splat(5)));
                self.state = .codes;
            },
            2 => try self.dynamicHeader(),
            else => return error.Corrupt,
        }
    }

    fn dynamicHeader(self: *Inflate) Error!void {
        const nlit = 257 + try self.take(5);
        const ndist = 1 + try self.take(5);
        const nclen = 4 + try self.take(4);
        if (nlit > 286 or ndist > 30) return error.Corrupt;
        var clen: [19]u8 = @splat(0);
        const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
        for (order[0..nclen]) |at| {
            try self.refill();
            clen[at] = @intCast(try self.take(3));
        }
        var code: Huffman(7, 19, plainEntry) = undefined;
        try code.build(&clen);
        var lengths: [286 + 30]u8 = undefined;
        const total = nlit + ndist;
        var i: usize = 0;
        while (i < total) {
            try self.refill();
            const e = code.decode(self.bits);
            if (e.kind == .bad) return error.Corrupt;
            try self.drop(e.len);
            if (e.value < 16) {
                lengths[i] = @intCast(e.value);
                i += 1;
                continue;
            }
            const value: u8 = if (e.value != 16) 0 else if (i > 0) lengths[i - 1] else return error.Corrupt;
            const n = switch (e.value) {
                16 => 3 + try self.take(2),
                17 => 3 + try self.take(3),
                else => 11 + try self.take(7),
            };
            if (i + n > total) return error.Corrupt;
            @memset(lengths[i..][0..n], value);
            i += n;
        }
        if (lengths[256] == 0) return error.Corrupt; // the block could never end
        try self.lit.build(lengths[0..nlit]);
        try self.dist.build(lengths[nlit..total]);
        self.state = .codes;
    }

    fn codes(self: *Inflate) Error!void {
        const out = &self.out;
        var pos = self.pos;
        defer self.pos = pos;
        while (pos < history + chunk) {
            // one round needs at most 15 + 5 + 15 + 13 bits
            if (self.nbits < 48) try self.refill();
            var e = self.lit.decode(self.bits);
            try self.drop(e.len);
            if (e.kind == .literal) {
                out[pos] = @truncate(e.value);
                pos += 1;
                continue;
            }
            if (e.kind == .end) return self.endBlock();
            if (e.kind == .bad) return error.Corrupt;
            const len = e.value + try self.take(e.extra);
            e = self.dist.decode(self.bits);
            if (e.kind == .bad) return error.Corrupt;
            try self.drop(e.len);
            const dist = e.value + try self.take(e.extra);
            if (dist > pos) return error.Corrupt;
            const to = pos + len;
            if (dist >= 16) {
                while (pos < to) : (pos += 16) out[pos..][0..16].* = out[pos - dist ..][0..16].*;
                pos = to;
            } else if (dist == 1) {
                @memset(out[pos..to], out[pos - 1]);
                pos = to;
            } else while (pos < to) : (pos += 1) {
                out[pos] = out[pos - dist];
            }
        }
    }
};

/// Step over a gzip member header (RFC 1952).
pub fn skipGzipHeader(in: *Reader) !void {
    const h = (try in.takeArray(10)).*;
    if (h[0] != 31 or h[1] != 139 or h[2] != 8) return error.Corrupt;
    if (h[3] & 4 != 0) try in.discardAll(try in.takeInt(u16, .little)); // extra field
    for ([_]u8{ 8, 16 }) |flag| if (h[3] & flag != 0) { // file name, comment
        while (try in.takeByte() != 0) {}
    };
    if (h[3] & 2 != 0) try in.discardAll(2); // header CRC
}

fn expectInflate(expected: ?[]const u8, data: []const u8) !void {
    const z = try std.testing.allocator.create(Inflate);
    defer std.testing.allocator.destroy(z);
    var in = Reader.fixed(data);
    z.init(&in);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    while (z.next() catch |e| return if (expected == null) {} else e) |part| try got.appendSlice(std.testing.allocator, part);
    try std.testing.expectEqualStrings(expected orelse return error.TestExpectedError, got.items);
}
test "stored, fixed and broken streams" {
    try expectInflate("hello", "\x01\x05\x00\xfa\xffhello");
    try expectInflate("", "\x03\x00");
    try expectInflate("a" ** 10, "\x4b\x4c\x84\x01\x00");
    try expectInflate("abc" ** 9, "\x4b\x4c\x4a\x4e\xc4\x81\x00");
    try expectInflate(null, "\x01\x05\x00\xfa\xffhel"); // cut short
    try expectInflate(null, "\x01\x05\x00\xfb\xffhello"); // length check
    try expectInflate(null, "\x07"); // block type 3
    try expectInflate(null, "\x03\x02"); // distance in front of the start
}
