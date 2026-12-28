// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// The values of jq: numbers that remember how they were written, strings, arrays and objects;
// comparison, JSON input and output.
//
// Values are never changed once somebody else can see them. An "update" of an array or object hands
// the storage over to the new version and leaves a note in the old one how to get back, so that
// building something step by step costs constant time per step.
const std = @import("std");
const u = @import("util.zig");
const Order = std.math.Order;

pub const Value = union(enum) {
    null,
    false,
    true,
    num: f64,
    lit: []const u8, // a number whose text says more than its f64
    str: []const u8,
    arr: *Arr,
    obj: *Obj,

    pub fn of(b: bool) Value {
        return if (b) .true else .false;
    }
    pub fn int(n: anytype) Value {
        return .{ .num = @floatFromInt(n) };
    }
    pub fn truthy(v: Value) bool {
        return v != .null and v != .false;
    }
    pub fn isNumber(v: Value) bool {
        return v == .num or v == .lit;
    }
    pub fn float(v: Value) f64 {
        return switch (v) {
            .num => |n| n,
            .lit => |t| std.fmt.parseFloat(f64, t) catch std.math.nan(f64),
            else => 0,
        };
    }
    pub fn kind(v: Value) []const u8 {
        return switch (v) {
            .null => "null",
            .false, .true => "boolean",
            .num, .lit => "number",
            .str => "string",
            .arr => "array",
            .obj => "object",
        };
    }
};

// ---------------------------------------------------------------- memory
// Everything is released at once, when the next input is read.
const Chunk = struct { next: ?*Chunk, size: usize };
const head = std.mem.alignForward(usize, @sizeOf(Chunk), 16);
var chunks: ?*Chunk = null; // in use, the newest first
var idle: ?*Chunk = null;
var at: usize = 16;
var limit: usize = 16;
/// Set while values are made that outlive the current input.
pub var permanent = false;

pub fn bytes(n_in: usize) [*]align(8) u8 {
    const n = (n_in + 7) & ~@as(usize, 7);
    if (permanent) return @alignCast((u.alloc.alignedAlloc(u8, .@"8", @max(n, 8)) catch @panic("out of memory")).ptr);
    if (limit - at < n) grow(n);
    const p = at;
    at += n;
    return @ptrFromInt(p);
}
fn grow(n: usize) void {
    const want = @max(n + head, 1 << 20);
    var c: *Chunk = undefined;
    if (idle != null and idle.?.size >= want) {
        c = idle.?;
        idle = c.next;
    } else {
        const m = u.alloc.alignedAlloc(u8, .@"16", want) catch @panic("out of memory");
        c = @ptrCast(m.ptr);
        c.size = want;
    }
    c.next = chunks;
    chunks = c;
    at = @intFromPtr(c) + head;
    limit = @intFromPtr(c) + c.size;
}
pub fn release() void {
    while (chunks) |c| {
        chunks = c.next;
        if (c.size > 1 << 20) {
            u.alloc.free(@as([*]align(16) u8, @ptrCast(@alignCast(c)))[0..c.size]);
        } else {
            c.next = idle;
            idle = c;
        }
    }
    at = 16;
    limit = 16;
    tail = .{};
}
pub fn alloc(comptime T: type, n: usize) []T {
    const p: [*]T = @ptrCast(@alignCast(bytes(n * @sizeOf(T))));
    return p[0..n];
}
pub fn create(comptime T: type, v: T) *T {
    const p = &alloc(T, 1)[0];
    p.* = v;
    return p;
}
pub fn dupe(s: []const u8) []const u8 {
    const m = alloc(u8, s.len);
    @memcpy(m, s);
    return m;
}
pub fn string(s: []const u8) Value {
    return .{ .str = dupe(s) };
}
// the string made last can grow in place
var tail: struct { end: usize = 0, cap: usize = 0 } = .{};
pub fn concat(a: []const u8, b: []const u8) []const u8 {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    const end = @intFromPtr(a.ptr) + a.len;
    if (!permanent and end == tail.end and tail.cap - end >= b.len) {
        const p: [*]u8 = @constCast(a.ptr);
        @memcpy(p[a.len..][0..b.len], b);
        tail.end += b.len;
        return p[0 .. a.len + b.len];
    }
    const n = a.len + b.len;
    const m = alloc(u8, if (n > 32) 2 * n else n);
    @memcpy(m[0..a.len], a);
    @memcpy(m[a.len..n], b);
    if (!permanent) tail = .{ .end = @intFromPtr(m.ptr) + n, .cap = @intFromPtr(m.ptr) + m.len };
    return m[0..n];
}

// ---------------------------------------------------------------- versions
/// Shared by arrays and objects: the newest version owns the storage.
fn Versions(comptime T: type, comptime Self: type) type {
    return struct {
        const Change = union(enum) { none, set: struct { i: usize, v: Value }, cut: usize, more: []T };

        fn valueOf(e: *T) *Value {
            return if (T == Value) e else &e.val;
        }
        fn reserve(s: *Self, extra: usize) void {
            if (s.cap - s.len >= extra) return;
            const cap = @max(s.cap *| 2, s.len + extra, 4);
            const m = alloc(T, cap);
            @memcpy(m[0..s.len], s.ptr[0..s.len]);
            s.ptr = m.ptr;
            s.cap = cap;
        }
        fn apply(s: *Self, c: Change) Change {
            switch (c) {
                .none => return .none,
                .set => |x| {
                    const slot = valueOf(&s.ptr[x.i]);
                    const old = slot.*;
                    slot.* = x.v;
                    return .{ .set = .{ .i = x.i, .v = old } };
                },
                .cut => |n| {
                    const gone = alloc(T, s.len - n);
                    @memcpy(gone, s.ptr[n..s.len]);
                    if (T == Value) {
                        s.len = n;
                    } else while (s.len > n) s.forget();
                    return .{ .more = gone };
                },
                .more => |l| {
                    const n = s.len;
                    if (T == Value) {
                        reserve(s, l.len);
                        @memcpy(s.ptr[n..][0..l.len], l);
                        s.len += l.len;
                    } else for (l) |e| s.add(e);
                    return .{ .cut = n };
                },
            }
        }
        /// Make this version the one that owns the storage.
        fn recall(s: *Self) void {
            @branchHint(.cold);
            var chain = u.Vec(*Self).init(u.alloc);
            defer chain.deinit();
            var x: ?*Self = s;
            while (x) |y| : (x = y.next) chain.push(y);
            var i = chain.items.len - 1;
            const newest = chain.items[i];
            if (i > 4) { // far away: a copy of its own, or two versions used in turn would go to and fro
                var own = copyOf(newest);
                while (i > 0) {
                    i -= 1;
                    _ = apply(&own, chain.items[i].change);
                }
                s.* = own;
                return;
            }
            while (i > 0) {
                i -= 1;
                const from = chain.items[i + 1];
                const to = chain.items[i];
                const back = apply(from, to.change);
                to.take(from);
                from.next = to;
                from.change = back;
            }
        }
        /// The version after `s`: it gets the storage, or a copy if `s` must stay as it is.
        fn successor(s: *Self) *Self {
            if (s.next != null) recall(s);
            if (s.frozen or s.len == 0) return create(Self, copyOf(s));
            const n = create(Self, .{});
            n.take(s);
            s.next = n;
            return n;
        }
        fn copyOf(s: *Self) Self {
            var n = Self{};
            const m = alloc(T, s.len + 4);
            @memcpy(m[0..s.len], s.ptr[0..s.len]);
            n.ptr = m.ptr;
            n.len = s.len;
            n.cap = m.len;
            if (T != Value) n.reindex();
            return n;
        }
    };
}

pub const Arr = struct {
    ptr: [*]Value = undefined,
    len: usize = 0,
    cap: usize = 0,
    next: ?*Arr = null,
    change: V.Change = .none,
    frozen: bool = false,
    const V = Versions(Value, Arr);

    fn take(self: *Arr, from: *Arr) void {
        self.ptr = from.ptr;
        self.len = from.len;
        self.cap = from.cap;
        self.next = null;
        self.change = .none;
    }
    pub fn items(self: *Arr) []Value {
        if (self.next != null) V.recall(self);
        return self.ptr[0..self.len];
    }
    /// Only for an array that nobody else has seen.
    pub fn push(self: *Arr, v: Value) void {
        if (self.len == self.cap) V.reserve(self, 1);
        self.ptr[self.len] = v;
        self.len += 1;
    }
    pub fn with(self: *Arr, i: usize, v: Value) *Arr {
        const n = V.successor(self);
        const linked = self.next == n;
        if (i < n.len) {
            if (linked) self.change = .{ .set = .{ .i = i, .v = n.ptr[i] } };
            n.ptr[i] = v;
            return n;
        }
        if (linked) self.change = .{ .cut = n.len };
        V.reserve(n, i + 1 - n.len);
        while (n.len < i) n.push(.null);
        n.push(v);
        return n;
    }
    pub fn plus(self: *Arr, more: *Arr) *Arr {
        if (more.items().len == 0) return self;
        const count = more.len;
        if (self.items().len == 0) return more;
        const extra = alloc(Value, count);
        @memcpy(extra, more.items());
        const n = V.successor(self);
        if (self.next == n) self.change = .{ .cut = n.len };
        V.reserve(n, count);
        for (extra) |v| n.push(v);
        return n;
    }
};
pub fn array(cap: usize) *Arr {
    const a = create(Arr, .{ .frozen = permanent });
    if (cap > 0) {
        a.ptr = alloc(Value, cap).ptr;
        a.cap = cap;
    }
    return a;
}
pub fn arrayOf(list: []const Value) Value {
    const a = array(list.len);
    for (list) |v| a.push(v);
    return .{ .arr = a };
}

pub const Entry = struct { key: []const u8, hash: u32, val: Value };
pub const Obj = struct {
    ptr: [*]Entry = undefined,
    len: usize = 0,
    cap: usize = 0,
    index: []u32 = &.{}, // entry number + 1; only for larger objects
    next: ?*Obj = null,
    change: V.Change = .none,
    frozen: bool = false,
    const V = Versions(Entry, Obj);

    fn hashOf(key: []const u8) u32 {
        return @truncate(std.hash.Wyhash.hash(7, key));
    }
    fn take(self: *Obj, from: *Obj) void {
        self.ptr = from.ptr;
        self.len = from.len;
        self.cap = from.cap;
        self.index = from.index;
        self.next = null;
        self.change = .none;
    }
    pub fn items(self: *Obj) []Entry {
        if (self.next != null) V.recall(self);
        return self.ptr[0..self.len];
    }
    fn reindex(self: *Obj) void {
        self.index = &.{};
        if (self.len <= 8) return;
        self.index = alloc(u32, std.math.ceilPowerOfTwoAssert(usize, self.len * 4));
        @memset(self.index, 0);
        for (self.ptr[0..self.len], 0..) |*e, i| self.link(e.hash, i);
    }
    fn link(self: *Obj, hash: u32, i: usize) void {
        const mask = self.index.len - 1;
        var k = hash & mask;
        while (self.index[k] != 0) k = (k + 1) & mask;
        self.index[k] = @intCast(i + 1);
    }
    fn add(self: *Obj, e: Entry) void {
        V.reserve(self, 1);
        self.ptr[self.len] = e;
        self.len += 1;
        if (self.index.len > 0 and self.len * 2 <= self.index.len) self.link(e.hash, self.len - 1) else if (self.len > 8) self.reindex();
    }
    /// Take away the entry added last: it is the last one of its chain.
    fn forget(self: *Obj) void {
        self.len -= 1;
        if (self.index.len == 0) return;
        const mask = self.index.len - 1;
        var k = self.ptr[self.len].hash & mask;
        while (self.index[k] != self.len + 1) k = (k + 1) & mask;
        self.index[k] = 0;
    }
    fn find(self: *Obj, key: []const u8, hash: u32) ?usize {
        if (self.next != null) V.recall(self);
        if (self.index.len == 0) {
            for (self.ptr[0..self.len], 0..) |*e, i| if (e.hash == hash and u.same(e.key, key)) return i;
            return null;
        }
        const mask = self.index.len - 1;
        var k = hash & mask;
        while (self.index[k] != 0) : (k = (k + 1) & mask) {
            const e = &self.ptr[self.index[k] - 1];
            if (e.hash == hash and u.same(e.key, key)) return self.index[k] - 1;
        }
        return null;
    }
    pub fn get(self: *Obj, key: []const u8) ?Value {
        const i = self.find(key, hashOf(key)) orelse return null;
        return self.ptr[i].val;
    }
    /// Only for an object that nobody else has seen.
    pub fn put(self: *Obj, key: []const u8, v: Value) void {
        const h = hashOf(key);
        if (self.find(key, h)) |i| self.ptr[i].val = v else self.add(.{ .key = key, .hash = h, .val = v });
    }
    pub fn with(self: *Obj, key: []const u8, v: Value) *Obj {
        const h = hashOf(key);
        const found = self.find(key, h);
        const n = V.successor(self);
        const linked = self.next == n;
        if (found) |i| {
            if (linked) self.change = .{ .set = .{ .i = i, .v = n.ptr[i].val } };
            n.ptr[i].val = v;
        } else {
            if (linked) self.change = .{ .cut = n.len };
            n.add(.{ .key = key, .hash = h, .val = v });
        }
        return n;
    }
    pub fn without(self: *Obj, key: []const u8) *Obj {
        const gone = self.find(key, hashOf(key)) orelse return self;
        const n = object();
        for (self.items(), 0..) |e, i| if (i != gone) n.add(e);
        return n;
    }
    pub fn sorted(self: *Obj) []Entry {
        const l = alloc(Entry, self.items().len);
        @memcpy(l, self.items());
        for (1..@max(l.len, 1)) |i| {
            if (std.mem.order(u8, l[i - 1].key, l[i].key) == .gt) {
                u.sort(Entry, l, {}, struct {
                    fn less(_: void, a: Entry, b: Entry) bool {
                        return std.mem.order(u8, a.key, b.key) == .lt;
                    }
                }.less);
                break;
            }
        }
        return l;
    }
};
pub fn object() *Obj {
    return create(Obj, .{ .frozen = permanent });
}

// ---------------------------------------------------------------- numbers
const Decimal = struct {
    neg: bool,
    digits: []const u8, // with the point in it
    exp: i64, // of the last digit
    count: usize, // of digits, without leading zeros

    fn parse(t: []const u8) ?Decimal {
        var i: usize = 0;
        const neg = t.len > 0 and t[0] == '-';
        if (t.len > 0 and (t[0] == '-' or t[0] == '+')) i = 1;
        const from = i;
        var seen: usize = 0;
        var point: ?usize = null;
        while (i < t.len) : (i += 1) {
            if (t[i] == '.' and point == null) point = i else if (std.ascii.isDigit(t[i])) seen += 1 else break;
        }
        if (seen == 0) return null;
        const to = i;
        var exp: i64 = 0;
        if (i < t.len) {
            if (t[i] | 32 != 'e') return null;
            i += 1;
            const minus = i < t.len and t[i] == '-';
            if (i < t.len and (t[i] == '-' or t[i] == '+')) i += 1;
            if (i == t.len) return null;
            for (t[i..]) |c| {
                if (!std.ascii.isDigit(c)) return null;
                exp = @min(exp * 10 + c - '0', 1_000_000_000);
            }
            if (minus) exp = -exp;
        }
        if (point) |p| exp -= @intCast(to - p - 1);
        var first = from;
        while (first < to and (t[first] == '0' or t[first] == '.')) first += 1;
        var n = to - first;
        if (point) |p| if (p > first) {
            n -= 1;
        };
        // zero: one digit is left
        return .{ .neg = neg, .digits = if (n == 0) "0" else t[first..to], .exp = exp, .count = @max(n, 1) };
    }
    fn text(d: Decimal, o: *u.Vec(u8)) void {
        if (d.neg) o.push('-');
        const n: i64 = @intCast(d.count);
        const adjusted = d.exp + n - 1;
        const plain = d.exp <= 0 and adjusted >= -6;
        const whole: i64 = if (plain) n + d.exp else 1; // digits before the point
        if (whole <= 0) {
            o.pushSlice("0.");
            o.pushN('0', @intCast(-whole));
        }
        var k: i64 = 0;
        for (d.digits) |c| if (c != '.') {
            if (k == whole and k > 0) o.push('.');
            o.push(c);
            k += 1;
        };
        if (!plain and adjusted != 0) {
            var b: [24]u8 = undefined;
            o.pushSlice(u.bufPrint(&b, "E{c}{d}", .{ @as(u8, if (adjusted < 0) '-' else '+'), @abs(adjusted) }) catch "");
        }
    }
    fn digit(d: Decimal, power: i64) u8 {
        const from_end = power - d.exp;
        if (from_end < 0 or from_end >= d.count) return '0';
        var k: i64 = 0;
        var i = d.digits.len;
        while (i > 0) {
            i -= 1;
            if (d.digits[i] == '.') continue;
            if (k == from_end) return d.digits[i];
            k += 1;
        }
        return '0';
    }
};
/// The number in `t`; null if it is none.
pub fn number(t: []const u8) ?Value {
    // up to 15 digits: the f64 says it all
    if (t.len <= 16 and t.len > 0) {
        var i: usize = @intFromBool(t[0] == '-');
        const from = i;
        var n: u64 = 0;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) n = n * 10 + t[i] - '0';
        if (i == t.len and i > from and i - from <= 15) {
            const f: f64 = @floatFromInt(n);
            return .{ .num = if (from == 1) -f else f };
        }
    }
    const d = Decimal.parse(t) orelse return null;
    var text = u.Vec(u8).init(u.alloc);
    defer text.deinit();
    d.text(&text);
    const f = std.fmt.parseFloat(f64, t) catch return null;
    var same: [40]u8 = undefined;
    if (std.math.isFinite(f) and u.same(numText(f, &same), text.items)) return .{ .num = f };
    return .{ .lit = dupe(text.items) };
}
pub fn negated(v: Value) Value {
    if (v == .num) return .{ .num = -v.num };
    if (v.lit[0] == '-') return .{ .lit = v.lit[1..] };
    return .{ .lit = concat("-", v.lit) };
}
pub fn numText(x: f64, buf: *[40]u8) []const u8 {
    if (std.math.isNan(x)) return "null";
    const f = std.math.clamp(x, -std.math.floatMax(f64), std.math.floatMax(f64));
    if (@abs(f) < 9e15 and @trunc(f) == f and !(f == 0 and std.math.signbit(f))) return u.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(f))}) catch "";
    // shortest digits that give the same number
    var tmp: [64]u8 = undefined;
    const e = u.bufPrint(&tmp, "{e}", .{@abs(f)}) catch "0e0";
    const cut = std.mem.indexOfScalar(u8, e, 'e').?;
    var digits: [32]u8 = undefined;
    var n: usize = 0;
    for (e[0..cut]) |c| if (c != '.') {
        digits[n] = c;
        n += 1;
    };
    const exp = std.fmt.parseInt(i32, e[cut + 1 ..], 10) catch 0;
    const point = exp + 1; // digits before the point
    var w = std.Io.Writer.fixed(buf);
    if (std.math.signbit(f)) w.writeByte('-') catch {};
    if (point <= -4 or point > @as(i32, @intCast(n)) + 15) {
        w.writeByte(digits[0]) catch {};
        if (n > 1) w.print(".{s}", .{digits[1..n]}) catch {};
        w.print("e{c}{d:0>2}", .{ @as(u8, if (exp < 0) '-' else '+'), @abs(exp) }) catch {};
    } else if (point <= 0) {
        w.writeAll("0.") catch {};
        w.splatByteAll('0', @intCast(-point)) catch {};
        w.writeAll(digits[0..n]) catch {};
    } else for (0..@max(n, @as(usize, @intCast(point)))) |i| {
        if (i == point) w.writeByte('.') catch {};
        w.writeByte(if (i < n) digits[i] else '0') catch {};
    }
    return w.buffered();
}

// ---------------------------------------------------------------- order
fn rank(v: Value) u8 {
    return switch (v) {
        .null => 0,
        .false => 1,
        .true => 2,
        .num, .lit => 3,
        .str => 4,
        .arr => 5,
        .obj => 6,
    };
}
pub fn compare(a: Value, b: Value) Order {
    const ra = rank(a);
    if (ra != rank(b)) return std.math.order(ra, rank(b));
    switch (a) {
        .null, .false, .true => return .eq,
        .num, .lit => {
            const x = a.float();
            const y = b.float();
            if (std.math.isNan(x)) return .lt; // also before itself
            if (std.math.isNan(y)) return .gt;
            if (a == .num and b == .num or x != y) return std.math.order(x, y);
            return exact(a, b);
        },
        .str => |s| return std.mem.order(u8, s, b.str),
        .arr => |x| {
            const y = b.arr;
            if (x == y) return .eq;
            var i: usize = 0;
            while (i < x.items().len and i < y.items().len) : (i += 1) {
                const r = compare(x.items()[i], y.items()[i]);
                if (r != .eq) return r;
            }
            return std.math.order(x.items().len, y.items().len);
        },
        .obj => |x| {
            if (x == b.obj) return .eq;
            const p = x.sorted();
            const q = b.obj.sorted();
            for (0..@min(p.len, q.len)) |i| {
                const r = std.mem.order(u8, p[i].key, q[i].key);
                if (r != .eq) return r;
            }
            if (p.len != q.len) return std.math.order(p.len, q.len);
            for (p, q) |s, t| {
                const r = compare(s.val, t.val);
                if (r != .eq) return r;
            }
            return .eq;
        },
    }
}
/// Numbers with the same f64, digit by digit.
fn exact(a: Value, b: Value) Order {
    var ba: [40]u8 = undefined;
    var bb: [40]u8 = undefined;
    const x = Decimal.parse(if (a == .lit) a.lit else numText(a.num, &ba)) orelse return .eq;
    const y = Decimal.parse(if (b == .lit) b.lit else numText(b.num, &bb)) orelse return .eq;
    var p = @max(x.exp + @as(i64, @intCast(x.count)), y.exp + @as(i64, @intCast(y.count)));
    const low = @min(x.exp, y.exp);
    if (p - low > 5000) return std.math.order(a.float(), b.float());
    while (p > low) {
        p -= 1;
        const r = std.math.order(x.digit(p), y.digit(p));
        if (r != .eq) return if (x.neg) r.invert() else r;
    }
    return .eq;
}

// ---------------------------------------------------------------- output
pub const Style = struct {
    indent: ?u8 = null, // null: everything in one line
    tab: bool = false,
    ascii: bool = false,
    sort: bool = false,
    colors: ?*const [8][]const u8 = null, // null false true numbers strings arrays objects keys
};
const reset = "\x1b[0m";
pub fn dump(o: *u.Vec(u8), v: Value, s: Style) void {
    dumpAt(o, v, s, 0);
}
fn mark(o: *u.Vec(u8), s: Style, k: usize, text: []const u8) void {
    if (s.colors) |c| o.pushSlice(c[k]);
    o.pushSlice(text);
    if (s.colors != null) o.pushSlice(reset);
}
fn newline(o: *u.Vec(u8), s: Style, depth: usize) void {
    const n = s.indent orelse return;
    o.push('\n');
    if (s.tab) o.pushN('\t', depth) else o.pushN(' ', n * depth);
}
fn dumpAt(o: *u.Vec(u8), v: Value, s: Style, depth: usize) void {
    var b: [40]u8 = undefined;
    switch (v) {
        .null => mark(o, s, 0, "null"),
        .false => mark(o, s, 1, "false"),
        .true => mark(o, s, 2, "true"),
        .num => |n| mark(o, s, if (std.math.isNan(n)) 0 else 3, numText(n, &b)),
        .lit => |t| mark(o, s, 3, t),
        .str => |t| {
            if (s.colors) |c| o.pushSlice(c[4]);
            quote(o, t, s.ascii);
            if (s.colors != null) o.pushSlice(reset);
        },
        .arr => |a| {
            const n = a.items().len;
            if (n == 0) return mark(o, s, 5, "[]");
            mark(o, s, 5, "[");
            for (0..n) |i| {
                if (i > 0) mark(o, s, 5, ",");
                newline(o, s, depth + 1);
                dumpAt(o, a.items()[i], s, depth + 1);
            }
            newline(o, s, depth);
            mark(o, s, 5, "]");
        },
        .obj => |x| {
            const n = x.items().len;
            if (n == 0) return mark(o, s, 6, "{}");
            const list: []Entry = if (s.sort) x.sorted() else x.items();
            mark(o, s, 6, "{");
            for (0..n) |i| {
                const e = if (s.sort) list[i] else x.items()[i];
                if (i > 0) mark(o, s, 6, ",");
                newline(o, s, depth + 1);
                if (s.colors) |c| o.pushSlice(c[7]);
                quote(o, e.key, s.ascii);
                if (s.colors != null) o.pushSlice(reset);
                mark(o, s, 6, ":");
                if (s.indent != null) o.push(' ');
                dumpAt(o, e.val, s, depth + 1);
            }
            newline(o, s, depth);
            mark(o, s, 6, "}");
        },
    }
}
pub fn quote(o: *u.Vec(u8), t: []const u8, ascii: bool) void {
    o.push('"');
    escape(o, t, ascii, false);
    o.push('"');
}
/// -r with -a: only the escapes for what is not ASCII.
pub fn escape(o: *u.Vec(u8), t: []const u8, ascii: bool, raw: bool) void {
    var from: usize = 0;
    var i: usize = 0;
    while (i < t.len) {
        const c = t[i];
        const special = if (c < 0x80) !raw and (c < 0x20 or c == '"' or c == '\\' or c == 0x7f) else ascii;
        if (!special) {
            i += 1;
            continue;
        }
        o.pushSlice(t[from..i]);
        var b: [16]u8 = undefined;
        if (c >= 0x80) {
            const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const p = std.unicode.utf8Decode(t[i..@min(t.len, i + n)]) catch 0xfffd;
            o.pushSlice((if (p < 0x10000) u.bufPrint(&b, "\\u{x:0>4}", .{p}) else u.bufPrint(&b, "\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + ((p - 0x10000) >> 10), 0xdc00 + ((p - 0x10000) & 0x3ff) })) catch "");
            i += n;
        } else {
            o.pushSlice(switch (c) {
                '"' => "\\\"",
                '\\' => "\\\\",
                8 => "\\b",
                9 => "\\t",
                10 => "\\n",
                12 => "\\f",
                13 => "\\r",
                else => u.bufPrint(&b, "\\u{x:0>4}", .{c}) catch "",
            });
            i += 1;
        }
        from = i;
    }
    o.pushSlice(t[from..]);
}
pub fn json(v: Value) []const u8 {
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    dump(&o, v, .{});
    return dupe(o.items);
}
/// `s` as valid UTF-8: every broken sequence becomes U+FFFD.
pub fn valid(s: []const u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            o.pushSlice("\u{fffd}");
            i += 1;
            continue;
        };
        var k: usize = 1;
        while (k < n and i + k < s.len and s[i + k] & 0xc0 == 0x80) k += 1;
        if (k == n and std.unicode.utf8ValidateSlice(s[i..][0..n])) o.pushSlice(s[i..][0..n]) else o.pushSlice("\u{fffd}");
        i += k;
    }
    return dupe(o.items);
}

// ---------------------------------------------------------------- input
pub const Parser = struct {
    const Open = struct { box: Value, key: ?[]const u8 = null };
    stack: u.Vec(Open),
    next: ?Value = null,
    token: u.Vec(u8),
    in_string: bool = false,
    escaped: bool = false,
    has_escapes: bool = false,
    line: usize = 1,
    column: usize = 0,
    seq: bool = false,
    control: bool = false,
    waiting: bool = false, // --seq: for the next record separator
    begun: bool = false,
    problem: []const u8 = "", // set when feed() returns .broken

    pub const Got = union(enum) { more, value: Value, broken };

    pub fn init() Parser {
        return .{ .stack = .init(u.alloc), .token = .init(u.alloc) };
    }
    pub fn deinit(self: *Parser) void {
        self.stack.deinit();
        self.token.deinit();
    }
    pub fn clear(self: *Parser) void {
        self.stack.items.len = 0;
        self.token.items.len = 0;
        self.next = null;
        self.in_string = false;
        self.escaped = false;
        self.has_escapes = false;
    }
    const Error = error{Broken};
    fn fail(self: *Parser, why: []const u8) Error {
        self.problem = why;
        return error.Broken;
    }
    fn value(self: *Parser, v: Value) Error!void {
        if (self.next != null) return self.fail("Expected separator between values");
        self.next = v;
    }
    /// The end of a word that is not a string.
    fn word(self: *Parser) Error!void {
        const t = self.token.items;
        if (t.len == 0) return;
        self.token.items.len = 0;
        const v: Value = switch (t[0]) {
            't' => if (u.same(t, "true")) .true else return self.fail("Invalid literal"),
            'f' => if (u.same(t, "false")) .false else return self.fail("Invalid literal"),
            '\'' => return self.fail("Invalid string literal; expected \", but got '"),
            'n' => if (u.same(t, "null")) .null else if (u.same(t, "nan")) .{ .num = std.math.nan(f64) } else return self.fail("Invalid literal"),
            else => number(t) orelse special(t) orelse return self.fail("Invalid numeric literal"),
        };
        try self.value(v);
    }
    pub fn special(t: []const u8) ?Value {
        const minus = t[0] == '-';
        const w = if (minus or t[0] == '+') t[1..] else t;
        if (std.ascii.eqlIgnoreCase(w, "nan")) return .{ .num = std.math.nan(f64) };
        const inf = std.math.inf(f64);
        if (std.ascii.eqlIgnoreCase(w, "infinity") or std.ascii.eqlIgnoreCase(w, "inf")) return .{ .num = if (minus) -inf else inf };
        return null;
    }
    fn close(self: *Parser) void {
        self.next = self.stack.items[self.stack.items.len - 1].box;
        self.stack.items.len -= 1;
    }
    fn sign(self: *Parser, c: u8) Error!void {
        const top: ?*Open = if (self.stack.items.len > 0) &self.stack.items[self.stack.items.len - 1] else null;
        switch (c) {
            '[', '{' => {
                if (self.stack.items.len >= 10000) return self.fail("Exceeds depth limit for parsing");
                if (self.next != null) return self.fail("Expected separator between values");
                self.stack.push(.{ .box = if (c == '[') .{ .arr = array(0) } else .{ .obj = object() } });
            },
            ':' => {
                const t = top orelse return self.fail("Expected string key before ':'");
                const v = self.next orelse return self.fail("Expected string key before ':'");
                if (t.box != .obj or t.key != null) return self.fail("':' not as part of an object");
                if (v != .str) return self.fail("Object keys must be strings");
                t.key = v.str;
                self.next = null;
            },
            ',' => {
                const t = top orelse return self.fail("Expected value before ','");
                const v = self.next orelse return self.fail("Expected value before ','");
                if (t.box == .arr) t.box.arr.push(v) else {
                    t.box.obj.put(t.key orelse return self.fail("Objects must consist of key:value pairs"), v);
                    t.key = null;
                }
                self.next = null;
            },
            ']' => {
                if (top == null or top.?.box != .arr) return self.fail("Unmatched ']'");
                if (self.next) |v| top.?.box.arr.push(v) else if (top.?.box.arr.len > 0) return self.fail("Expected another array element");
                self.close();
            },
            '}' => {
                if (top == null) return self.fail("Unmatched '}'");
                const t = top.?;
                if (self.next) |v| {
                    if (t.box != .obj or t.key == null) return self.fail("Objects must consist of key:value pairs");
                    t.box.obj.put(t.key.?, v);
                } else {
                    if (t.box != .obj or t.key != null) return self.fail("Unmatched '}'");
                    if (t.box.obj.len > 0) return self.fail("Expected another key-value pair");
                }
                self.close();
            },
            else => {},
        }
    }
    fn text(self: *Parser) Error!void {
        const t = self.token.items;
        var s: []const u8 = undefined;
        if (!self.has_escapes) s = dupe(t) else {
            const m = alloc(u8, t.len);
            var n: usize = 0;
            var i: usize = 0;
            while (i < t.len) {
                if (t[i] != '\\') {
                    m[n] = t[i];
                    n += 1;
                    i += 1;
                    continue;
                }
                i += 2;
                m[n] = switch (t[i - 1]) {
                    '"', '\\', '/' => t[i - 1],
                    'b' => 8,
                    'f' => 12,
                    't' => 9,
                    'n' => 10,
                    'r' => 13,
                    'u' => {
                        var p = try self.hex(t, i);
                        i += 4;
                        if (p >= 0xdc00 and p < 0xe000) return self.fail("Invalid \\uXXXX\\uXXXX surrogate pair escape");
                        if (p >= 0xd800 and p < 0xdc00) {
                            if (i + 6 > t.len or t[i] != '\\' or t[i + 1] != 'u') return self.fail("Invalid \\uXXXX\\uXXXX surrogate pair escape");
                            const q = try self.hex(t, i + 2);
                            if (q < 0xdc00 or q > 0xdfff) return self.fail("Invalid \\uXXXX\\uXXXX surrogate pair escape");
                            i += 6;
                            p = 0x10000 + ((p - 0xd800) << 10) + (q - 0xdc00);
                        }
                        n += std.unicode.utf8Encode(@intCast(p), m[n..]) catch 0;
                        continue;
                    },
                    else => return self.fail("Invalid escape"),
                };
                n += 1;
            }
            s = m[0..n];
        }
        self.token.items.len = 0;
        self.has_escapes = false;
        try self.value(.{ .str = valid(s) });
    }
    fn hex(self: *Parser, t: []const u8, i: usize) Error!u32 {
        if (i + 4 > t.len) return self.fail("Invalid \\uXXXX escape");
        var p: u32 = 0;
        for (t[i..][0..4]) |c| p = p * 16 + (std.fmt.charToDigit(c, 16) catch return self.fail("Invalid characters in \\uXXXX escape"));
        return p;
    }
    fn complete(self: *Parser) ?Value {
        if (self.stack.items.len > 0) return null;
        defer self.next = null;
        return self.next;
    }
    /// Reads from data[pos.*..] until a value is complete.
    pub fn feed(self: *Parser, data: []const u8, pos: *usize) Got {
        const got = self.scan(data, pos) catch return .broken;
        return if (got) |v| .{ .value = v } else .more;
    }
    fn scan(self: *Parser, data: []const u8, pos: *usize) Error!?Value {
        var i = pos.*;
        defer pos.* = i;
        while (i < data.len) {
            if (self.in_string) {
                const from = i;
                while (i < data.len) : (i += 1) {
                    const c = data[i];
                    if (self.escaped) {
                        self.escaped = false;
                    } else if (c == '"') break else if (c == '\\') {
                        self.escaped = true;
                        self.has_escapes = true;
                    } else if (c < 0x20) {
                        if (self.seq and c == 0x1e) break;
                        self.control = true;
                    }
                    if (c == '\n') {
                        self.line += 1;
                        self.column = 0;
                    } else self.column += 1;
                }
                self.token.pushSlice(data[from..i]);
                if (i == data.len) return null;
                if (data[i] == '"') {
                    i += 1;
                    self.column += 1;
                    self.in_string = false;
                    if (self.control) {
                        self.control = false;
                        return self.fail("Invalid string: control characters from U+0000 through U+001F must be escaped");
                    }
                    try self.text();
                    if (self.complete()) |v| return v;
                    continue;
                }
            }
            const c = data[i];
            i += 1;
            if (c == '\n') {
                self.line += 1;
                self.column = 0;
            } else self.column += 1;
            if (self.seq) {
                if (c == 0x1e) {
                    const cut = self.in_string or self.stack.items.len > 0 or self.token.items.len > 0 or self.next != null;
                    self.waiting = false;
                    if (cut) {
                        const v = self.next;
                        const whole = !self.in_string and self.stack.items.len == 0 and self.token.items.len == 0;
                        self.clear();
                        if (whole) return v;
                        return self.fail("Truncated value");
                    }
                    self.begun = true;
                    continue;
                }
                if (!self.begun or self.waiting) continue;
            }
            switch (c) {
                ' ', '\t', '\r', '\n', 0 => try self.word(),
                ':', ',', ']', '}' => {
                    try self.word();
                    try self.sign(c);
                },
                '[', '{', '"' => {
                    try self.word();
                    if (self.complete()) |v| { // a number ends here: first things first
                        i -= 1;
                        self.column -= 1;
                        return v;
                    }
                    if (c == '"') self.in_string = true else try self.sign(c);
                },
                else => {
                    self.token.push(c);
                    continue;
                },
            }
            if (self.complete()) |v| return v;
        }
        return null;
    }
    /// The end of all input: a last value, or null.
    pub fn end(self: *Parser) Error!?Value {
        if (self.seq and (!self.begun or self.waiting)) return self.fail("Unfinished abandoned text");
        if (self.in_string) return self.fail("Unfinished string");
        try self.word();
        if (self.stack.items.len > 0) return self.fail("Unfinished JSON term");
        return self.complete();
    }
};
