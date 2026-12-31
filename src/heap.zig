// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// The allocator behind util.alloc. The malloc of the libc that Zig bundles (its brk allocator,
// in a single-threaded build) rounds every request plus a header up to a power of two, so a
// 4 KiB buffer takes 8 KiB and a 33 MiB one 64 MiB; it never gives memory back, and a realloc
// that leaves its power of two copies the whole block. Here:
//   - small blocks (up to 128 KiB) come in four sizes per power of two, without a header (a Zig
//     allocator is told the size again on free), from free lists; fresh ones are cut one after
//     the other from mapped chunks;
//   - larger ones are mappings of their own: freeing gives them back to the system, and growing
//     or shrinking one moves pages (mremap) instead of copying them.
// C code (musl itself) keeps using malloc. The functions stay out of line: inlined into every
// call site they would only make the program bigger.
const std = @import("std");
const linux = std.os.linux;

pub const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &vtable };
const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

const min_align = 16; // what every small block has
const small_max = 128 << 10;
const classes = 8 + (17 - 7) * 4; // 16..128 in steps of 16, then four steps per power of two
const chunk = 1 << 20;

var free_lists: [classes]?*Free = @splat(null);
var cur: usize = 0; // where the next fresh small block is cut
var end: usize = 0;
const Free = struct { next: ?*Free };

const Shift = std.math.Log2Int(usize);
/// The class of a small block for `n` bytes.
fn classOf(n: usize) usize {
    if (n <= 128) return (@max(n, 1) + 15) / 16 - 1;
    const e: Shift = std.math.log2_int(usize, n - 1); // 2^e < n <= 2^(e+1)
    const step: Shift = e - 2;
    const k = (n - (@as(usize, 1) << e) + (@as(usize, 1) << step) - 1) >> step; // 1..4
    return 8 + (@as(usize, e) - 7) * 4 + (k - 1);
}
fn classSize(class: usize) usize {
    if (class < 8) return (class + 1) * 16;
    const e: Shift = @intCast((class - 8) / 4 + 7);
    const k = (class - 8) % 4 + 1;
    return (@as(usize, 1) << e) + k * (@as(usize, 1) << (e - 2));
}

/// A mapping of its own.
inline fn mapped(len: usize, alignment: std.mem.Alignment) bool {
    return len > small_max or alignment.toByteUnits() > min_align;
}
inline fn pages(len: usize) usize {
    return std.mem.alignForward(usize, len, std.heap.pageSize());
}
/// Beyond a page of alignment: whatever the page allocator does.
inline fn huge(alignment: std.mem.Alignment) bool {
    return alignment.toByteUnits() > std.heap.pageSize();
}

fn map(len: usize) ?[*]u8 {
    const rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @ptrFromInt(rc);
}

noinline fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    if (huge(alignment)) return std.heap.page_allocator.rawAlloc(len, alignment, ra);
    if (mapped(len, alignment)) {
        if (len > std.math.maxInt(usize) - std.heap.pageSize()) return null;
        return map(pages(len));
    }
    const class = classOf(len);
    if (free_lists[class]) |f| {
        free_lists[class] = f.next;
        return @ptrCast(f);
    }
    const size = classSize(class);
    if (end - cur < size) {
        const fresh = map(chunk) orelse return null;
        cur = @intFromPtr(fresh);
        end = cur + chunk;
    }
    const p: [*]u8 = @ptrFromInt(cur);
    cur += size;
    return p;
}

noinline fn resize(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
    if (huge(alignment)) return std.heap.page_allocator.rawResize(buf, alignment, new_len, ra);
    const was = mapped(buf.len, alignment);
    if (was != mapped(new_len, alignment)) return false;
    if (!was) return classOf(buf.len) == classOf(new_len);
    if (new_len > std.math.maxInt(usize) - std.heap.pageSize()) return false;
    const old = pages(buf.len);
    const new = pages(new_len);
    if (new == old) return true;
    if (new < old) {
        _ = linux.munmap(buf.ptr + new, old - new);
        return true;
    }
    return linux.errno(linux.mremap(buf.ptr, old, new, .{}, null)) == .SUCCESS;
}

noinline fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    if (huge(alignment)) return std.heap.page_allocator.rawRemap(buf, alignment, new_len, ra);
    if (resize(ctx, buf, alignment, new_len, ra)) return buf.ptr;
    if (!mapped(buf.len, alignment) or !mapped(new_len, alignment)) return null;
    if (new_len > std.math.maxInt(usize) - std.heap.pageSize()) return null;
    // let the system move the pages
    const rc = linux.mremap(buf.ptr, pages(buf.len), pages(new_len), .{ .MAYMOVE = true }, null);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @ptrFromInt(rc);
}

noinline fn free(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
    if (huge(alignment)) return std.heap.page_allocator.rawFree(buf, alignment, ra);
    if (mapped(buf.len, alignment)) {
        _ = linux.munmap(buf.ptr, pages(buf.len));
        return;
    }
    const class = classOf(buf.len);
    const f: *Free = @ptrCast(@alignCast(buf.ptr));
    f.next = free_lists[class];
    free_lists[class] = f;
}

test "classes" {
    var n: usize = 0;
    while (n <= small_max) : (n += 1) {
        const c = classOf(n);
        try std.testing.expect(c < classes);
        try std.testing.expect(classSize(c) >= n and classSize(c) % min_align == 0);
        if (c > 0) try std.testing.expect(classSize(c - 1) < @max(n, 1));
    }
    try std.testing.expectEqual(classes - 1, classOf(small_max));
}

test "standard allocator tests" {
    try std.heap.testAllocator(allocator);
    try std.heap.testAllocatorAligned(allocator);
    try std.heap.testAllocatorLargeAlignment(allocator);
    try std.heap.testAllocatorAlignedShrink(allocator);
}

test "blocks keep their contents" {
    var rng = std.Random.DefaultPrng.init(1);
    const r = rng.random();
    var bufs: [256][]u8 = @splat(&.{});
    for (0..20000) |_| {
        const i = r.uintLessThan(usize, bufs.len);
        const n = switch (r.uintLessThan(u8, 4)) {
            0 => r.uintLessThan(usize, 64),
            1 => r.uintLessThan(usize, 4096),
            2 => r.uintLessThan(usize, 300 << 10),
            else => r.uintLessThan(usize, 3 << 20),
        } + 1;
        if (bufs[i].len > 0) {
            for (bufs[i], 0..) |b, k| try std.testing.expectEqual(@as(u8, @truncate(i *% 31 +% k)), b);
            if (r.boolean()) {
                allocator.free(bufs[i]);
                bufs[i] = &.{};
                continue;
            }
            const old = bufs[i].len;
            bufs[i] = try allocator.realloc(bufs[i], n);
            for (bufs[i][0..@min(n, old)], 0..) |b, k| try std.testing.expectEqual(@as(u8, @truncate(i *% 31 +% k)), b);
        } else bufs[i] = try allocator.alloc(u8, n);
        try std.testing.expect(@intFromPtr(bufs[i].ptr) % min_align == 0);
        for (bufs[i], 0..) |*b, k| b.* = @truncate(i *% 31 +% k);
    }
    for (bufs) |b| allocator.free(b);
}

/// std.heap.ArenaAllocator without its atomic operations, which a single-threaded program pays
/// for at every allocation: the shell takes an arena for each command. The same interface (init,
/// allocator, reset, deinit); memory is taken in chunks of growing size, a large request gets a
/// chunk of its own behind the current one, and the last allocation can grow, shrink or be freed.
pub const Arena = struct {
    child: std.mem.Allocator,
    chunks: ?*Chunk = null, // the current one first
    used: usize = 0, // of the current chunk, header included

    const Chunk = struct { next: ?*Chunk, len: usize };
    const hdr = std.mem.alignForward(usize, @sizeOf(Chunk), min_align);
    const first_len = 4096;
    const max_len = 64 << 10;

    pub const ResetMode = std.heap.ArenaAllocator.ResetMode;

    pub fn init(child: std.mem.Allocator) Arena {
        return .{ .child = child };
    }
    pub fn allocator(self: *Arena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = arenaAlloc, .resize = arenaResize, .remap = arenaRemap, .free = arenaFree } };
    }
    fn bytes(c: *Chunk) []align(min_align) u8 {
        return @as([*]align(min_align) u8, @ptrCast(@alignCast(c)))[0..c.len];
    }
    pub fn deinit(self: *Arena) void {
        var it = self.chunks;
        while (it) |c| {
            it = c.next;
            self.child.free(bytes(c));
        }
        self.* = .{ .child = self.child };
    }
    /// Forget every allocation; keep one chunk of at most the limit. True: always.
    pub fn reset(self: *Arena, mode: ResetMode) bool {
        const limit: usize = switch (mode) {
            .free_all => 0,
            .retain_capacity => std.math.maxInt(usize),
            .retain_with_limit => |n| n,
        };
        var keep: ?*Chunk = null;
        var it = self.chunks;
        while (it) |c| {
            it = c.next;
            if (c.len <= limit and (keep == null or c.len > keep.?.len)) {
                if (keep) |k| self.child.free(bytes(k));
                keep = c;
            } else self.child.free(bytes(c));
        }
        if (keep) |k| k.next = null;
        self.chunks = keep;
        self.used = hdr;
        return true;
    }

    fn arenaAlloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (self.chunks) |c| {
            const at = alignment.forward(@intFromPtr(c) + self.used) - @intFromPtr(c);
            if (at + n <= c.len) {
                self.used = at + n;
                return @ptrFromInt(@intFromPtr(c) + at);
            }
        }
        return self.fresh(n, alignment);
    }
    noinline fn fresh(self: *Arena, n: usize, alignment: std.mem.Alignment) ?[*]u8 {
        const need = std.math.add(usize, n, hdr + alignment.toByteUnits()) catch return null;
        const prev = if (self.chunks) |c| c.len else 0;
        const step = std.math.clamp(prev *| 2, first_len, max_len);
        const own = need > step / 4 and self.chunks != null; // keep the current chunk current
        const len = if (own) need else @max(need, step);
        const m = self.child.alignedAlloc(u8, .fromByteUnits(min_align), len) catch return null;
        const c: *Chunk = @ptrCast(m.ptr);
        c.len = len;
        const at = alignment.forward(@intFromPtr(c) + hdr) - @intFromPtr(c);
        if (own) {
            const current = self.chunks.?;
            c.next = current.next;
            current.next = c;
        } else {
            c.next = self.chunks;
            self.chunks = c;
            self.used = at + n;
        }
        return @ptrFromInt(@intFromPtr(c) + at);
    }
    /// Is `buf` the last allocation in the current chunk?
    fn isLast(self: *Arena, buf: []u8) ?*Chunk {
        const c = self.chunks orelse return null;
        return if (@intFromPtr(buf.ptr) + buf.len == @intFromPtr(c) + self.used) c else null;
    }
    fn arenaResize(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        const c = self.isLast(buf) orelse return new_len <= buf.len;
        const start = @intFromPtr(buf.ptr) - @intFromPtr(c);
        if (new_len > c.len - start) return false;
        self.used = start + new_len;
        return true;
    }
    fn arenaRemap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (arenaResize(ctx, buf, alignment, new_len, ra)) buf.ptr else null;
    }
    fn arenaFree(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (self.isLast(buf)) |_| self.used -= buf.len;
    }
};

test "arena" {
    var arena = Arena.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.heap.testAllocator(a);
    try std.heap.testAllocatorAligned(a);
    var rng = std.Random.DefaultPrng.init(5);
    const r = rng.random();
    for (0..3) |round| {
        var keep: [64][]u8 = undefined;
        for (&keep, 0..) |*k, i| {
            const n = 1 + if (i % 9 == 0) r.uintLessThan(usize, 100 << 10) else r.uintLessThan(usize, 300);
            if (r.boolean()) {
                const al: std.mem.Alignment = @enumFromInt(r.uintLessThan(u3, 6));
                k.* = (a.rawAlloc(n, al, 0) orelse return error.OutOfMemory)[0..n];
                try std.testing.expect(al.check(@intFromPtr(k.ptr)));
            } else {
                k.* = try a.alloc(u8, n);
                @memset(k.*, @truncate(i));
                if (r.boolean()) k.* = try a.realloc(k.*, n + 50);
            }
            @memset(k.*, @truncate(i));
        }
        for (keep, 0..) |k, i| for (k) |b| try std.testing.expectEqual(@as(u8, @truncate(i)), b);
        _ = arena.reset(if (round == 0) .{ .retain_with_limit = 16384 } else .retain_capacity);
    }
}
