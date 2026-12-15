// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// ppmd.zig - PPMd variant H (Dmitry Shkarin) as used by RAR 2.9-4.x text mode.
// The model follows the public-domain PPMd var.H design (same as 7-Zip's Ppmd7);
// the arithmetic decoder is RAR's carry-less range coder.
const std = @import("std");
const u = @import("util.zig");
const rc = @import("rarcore.zig");

const MAX_FREQ = 124;
const UNIT_SIZE = 12;
const NUM_INDEXES = 38;
const INT_BITS = 7;
const PERIOD_BITS = 7;
const BIN_SCALE = 1 << (INT_BITS + PERIOD_BITS);
const TOP: u32 = 1 << 24;
const BOT: u32 = 1 << 15;

const init_bin_esc = [8]u16{ 0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051 };
const exp_escape = [16]u8{ 25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2 };

const See = struct { summ: u16 = 0, shift: u8 = 0, count: u8 = 0 };

pub const Ppm = struct {
    mem: []u8 = &.{},
    size: u32 = 0,
    align_offset: u32 = 0,
    min_ctx: u32 = 0,
    max_ctx: u32 = 0,
    found: u32 = 0,
    order_fall: u32 = 0,
    init_esc: u32 = 0,
    prev_success: u32 = 0,
    max_order: u32 = 0,
    hi_bits_flag: u32 = 0,
    run_length: i32 = 0,
    init_rl: i32 = 0,
    glue_count: u32 = 0,
    text: u32 = 0,
    units_start: u32 = 0,
    lo_unit: u32 = 0,
    hi_unit: u32 = 0,
    indx2units: [NUM_INDEXES]u8 = undefined,
    units2indx: [128]u8 = undefined,
    free_list: [NUM_INDEXES]u32 = @splat(0),
    ns2indx: [256]u8 = undefined,
    ns2bsindx: [256]u8 = undefined,
    hb2flag: [256]u8 = undefined,
    see: [400]See = @splat(.{}),
    dummy_see: See = .{},
    bin_summ: [128][64]u16 = undefined,
    // range decoder
    low: u32 = 0,
    code: u32 = 0,
    range: u32 = 0,
    ready: bool = false,
    char_mask: [256]u8 = undefined,

    // ---- raw memory access ----
    inline fn r8(self: *const Ppm, o: u32) u8 {
        return self.mem[o];
    }
    inline fn w8(self: *Ppm, o: u32, v: u8) void {
        self.mem[o] = v;
    }
    inline fn r16(self: *const Ppm, o: u32) u16 {
        return std.mem.readInt(u16, self.mem[o..][0..2], .little);
    }
    inline fn w16(self: *Ppm, o: u32, v: u16) void {
        std.mem.writeInt(u16, self.mem[o..][0..2], v, .little);
    }
    inline fn r32(self: *const Ppm, o: u32) u32 {
        return std.mem.readInt(u32, self.mem[o..][0..4], .little);
    }
    inline fn w32(self: *Ppm, o: u32, v: u32) void {
        std.mem.writeInt(u32, self.mem[o..][0..4], v, .little);
    }
    // context fields
    inline fn numStats(self: *const Ppm, c: u32) u32 {
        return self.r16(c);
    }
    inline fn summFreq(self: *const Ppm, c: u32) u32 {
        return self.r16(c + 2);
    }
    inline fn stats(self: *const Ppm, c: u32) u32 {
        return self.r32(c + 4);
    }
    inline fn suffix(self: *const Ppm, c: u32) u32 {
        return self.r32(c + 8);
    }
    // state fields
    inline fn sSym(self: *const Ppm, s: u32) u8 {
        return self.mem[s];
    }
    inline fn sFreq(self: *const Ppm, s: u32) u32 {
        return self.mem[s + 1];
    }
    inline fn sSucc(self: *const Ppm, s: u32) u32 {
        return self.r32(s + 2);
    }
    inline fn setSucc(self: *Ppm, s: u32, v: u32) void {
        self.w32(s + 2, v);
    }
    fn copyState(self: *Ppm, dst: u32, src: u32) void {
        var tmp: [6]u8 = undefined;
        @memcpy(&tmp, self.mem[src..][0..6]);
        @memcpy(self.mem[dst..][0..6], &tmp);
    }
    fn swapStates(self: *Ppm, a: u32, b: u32) void {
        var t: [6]u8 = undefined;
        @memcpy(&t, self.mem[a..][0..6]);
        @memcpy(self.mem[a..][0..6], self.mem[b..][0..6]);
        @memcpy(self.mem[b..][0..6], &t);
    }

    inline fn i2u(self: *const Ppm, i: u32) u32 {
        return self.indx2units[i];
    }
    inline fn u2i(self: *const Ppm, nu: u32) u32 {
        return self.units2indx[nu - 1];
    }

    // ---- sub-allocator ----
    fn insertNode(self: *Ppm, node: u32, indx: u32) void {
        self.w32(node, self.free_list[indx]);
        self.free_list[indx] = node;
    }
    fn removeNode(self: *Ppm, indx: u32) u32 {
        const node = self.free_list[indx];
        self.free_list[indx] = self.r32(node);
        return node;
    }
    fn splitBlock(self: *Ppm, ptr_in: u32, old_indx: u32, new_indx: u32) void {
        const nu = self.i2u(old_indx) - self.i2u(new_indx);
        const ptr = ptr_in + self.i2u(new_indx) * UNIT_SIZE;
        var i = self.u2i(nu);
        if (self.i2u(i) != nu) {
            i -= 1;
            const k = self.i2u(i);
            self.insertNode(ptr + k * UNIT_SIZE, nu - k - 1);
        }
        self.insertNode(ptr, i);
    }
    fn glueFreeBlocks(self: *Ppm) void {
        const head: u32 = self.align_offset + self.size;
        var n: u32 = head;
        self.glue_count = 255;
        var i: u32 = 0;
        while (i < NUM_INDEXES) : (i += 1) {
            const nu: u16 = @intCast(self.i2u(i));
            var next = self.free_list[i];
            self.free_list[i] = 0;
            while (next != 0) {
                const node = next;
                self.w32(node + 4, n); // node->Next = n
                self.w32(n + 8, next); // NODE(n)->Prev = next
                n = next;
                next = self.r32(node);
                self.w16(node, 0); // Stamp
                self.w16(node + 2, nu); // NU
            }
        }
        self.w16(head, 1);
        self.w32(head + 4, n);
        self.w32(n + 8, head);
        if (self.lo_unit != self.hi_unit) self.w16(self.lo_unit, 1);
        // glue
        while (n != head) {
            const node = n;
            var nu: u32 = self.r16(node + 2);
            while (true) {
                const node2 = node + nu * UNIT_SIZE;
                nu += self.r16(node2 + 2);
                if (self.r16(node2) != 0 or nu >= 0x10000) break;
                const prev2 = self.r32(node2 + 8);
                const next2 = self.r32(node2 + 4);
                self.w32(prev2 + 4, next2);
                self.w32(next2 + 8, prev2);
                self.w16(node + 2, @intCast(nu));
            }
            n = self.r32(node + 4);
        }
        // refill free lists
        n = self.r32(head + 4);
        while (n != head) {
            var node = n;
            const next = self.r32(node + 4);
            var nu: u32 = self.r16(node + 2);
            while (nu > 128) : (nu -= 128) {
                self.insertNode(node, NUM_INDEXES - 1);
                node += 128 * UNIT_SIZE;
            }
            var idx = self.u2i(nu);
            if (self.i2u(idx) != nu) {
                idx -= 1;
                const k = self.i2u(idx);
                self.insertNode(node + k * UNIT_SIZE, nu - k - 1);
            }
            self.insertNode(node, idx);
            n = next;
        }
    }
    fn allocUnitsRare(self: *Ppm, indx: u32) u32 {
        if (self.glue_count == 0) {
            self.glueFreeBlocks();
            if (self.free_list[indx] != 0) return self.removeNode(indx);
        }
        var i = indx;
        while (true) {
            i += 1;
            if (i == NUM_INDEXES) {
                const num_bytes = self.i2u(indx) * UNIT_SIZE;
                self.glue_count -%= 1;
                if (self.units_start - self.text > num_bytes) {
                    self.units_start -= num_bytes;
                    return self.units_start;
                }
                return 0;
            }
            if (self.free_list[i] != 0) break;
        }
        const ret = self.removeNode(i);
        self.splitBlock(ret, i, indx);
        return ret;
    }
    fn allocUnits(self: *Ppm, indx: u32) u32 {
        if (self.free_list[indx] != 0) return self.removeNode(indx);
        const num_bytes = self.i2u(indx) * UNIT_SIZE;
        if (num_bytes <= self.hi_unit - self.lo_unit) {
            const r = self.lo_unit;
            self.lo_unit += num_bytes;
            return r;
        }
        return self.allocUnitsRare(indx);
    }
    fn shrinkUnits(self: *Ppm, old_ptr: u32, old_nu: u32, new_nu: u32) u32 {
        const ia = self.u2i(old_nu);
        const ib = self.u2i(new_nu);
        if (ia == ib) return old_ptr;
        if (self.free_list[ib] != 0) {
            const ptr = self.removeNode(ib);
            std.mem.copyForwards(u8, self.mem[ptr..][0 .. new_nu * UNIT_SIZE], self.mem[old_ptr..][0 .. new_nu * UNIT_SIZE]);
            self.insertNode(old_ptr, ia);
            return ptr;
        }
        self.splitBlock(old_ptr, ia, ib);
        return old_ptr;
    }

    // ---- model ----
    fn restartModel(self: *Ppm) void {
        self.free_list = @splat(0);
        self.text = self.align_offset;
        self.hi_unit = self.text + self.size;
        self.units_start = self.hi_unit - self.size / 8 / UNIT_SIZE * 7 * UNIT_SIZE;
        self.lo_unit = self.units_start;
        self.glue_count = 0;
        self.order_fall = self.max_order;
        self.init_rl = -@as(i32, @intCast(@min(self.max_order, 12))) - 1;
        self.run_length = self.init_rl;
        self.prev_success = 0;
        self.hi_unit -= UNIT_SIZE;
        self.min_ctx = self.hi_unit;
        self.max_ctx = self.hi_unit;
        const c = self.min_ctx;
        self.w32(c + 8, 0);
        self.w16(c, 256);
        self.w16(c + 2, 256 + 1);
        self.found = self.lo_unit;
        self.lo_unit += (256 / 2) * UNIT_SIZE;
        self.w32(c + 4, self.found);
        var i: u32 = 0;
        while (i < 256) : (i += 1) {
            const s = self.found + i * 6;
            self.w8(s, @intCast(i));
            self.w8(s + 1, 1);
            self.setSucc(s, 0);
        }
        i = 0;
        while (i < 128) : (i += 1) {
            var k: usize = 0;
            while (k < 8) : (k += 1) {
                const val: u16 = @intCast(BIN_SCALE - @as(u32, init_bin_esc[k]) / (i + 2));
                var m: usize = 0;
                while (m < 64) : (m += 8) self.bin_summ[i][k + m] = val;
            }
        }
        i = 0;
        while (i < 25) : (i += 1) {
            var k: usize = 0;
            while (k < 16) : (k += 1) {
                self.see[i * 16 + k] = .{ .shift = PERIOD_BITS - 4, .summ = @intCast((5 * i + 10) << (PERIOD_BITS - 4)), .count = 4 };
            }
        }
    }

    fn construct(self: *Ppm) void {
        var k: u32 = 0;
        var i: u32 = 0;
        while (i < NUM_INDEXES) : (i += 1) {
            var step: u32 = if (i >= 12) 4 else (i >> 2) + 1;
            while (step > 0) : (step -= 1) {
                self.units2indx[k] = @intCast(i);
                k += 1;
            }
            self.indx2units[i] = @intCast(k);
        }
        self.ns2bsindx[0] = 0 << 1;
        self.ns2bsindx[1] = 1 << 1;
        @memset(self.ns2bsindx[2..11], 2 << 1);
        @memset(self.ns2bsindx[11..256], 3 << 1);
        i = 0;
        while (i < 3) : (i += 1) self.ns2indx[i] = @intCast(i);
        var m: u32 = i;
        k = 1;
        while (i < 256) : (i += 1) {
            self.ns2indx[i] = @intCast(m);
            k -= 1;
            if (k == 0) {
                m += 1;
                k = m - 2;
            }
        }
        @memset(self.hb2flag[0..0x40], 0);
        @memset(self.hb2flag[0x40..256], 8);
    }

    fn createSuccessors(self: *Ppm, skip: bool) u32 {
        var c = self.min_ctx;
        const up_branch = self.sSucc(self.found);
        var ps: [64]u32 = undefined;
        var num_ps: usize = 0;
        if (!skip) {
            ps[num_ps] = self.found;
            num_ps += 1;
        }
        const fsym = self.sSym(self.found);
        while (self.suffix(c) != 0) {
            c = self.suffix(c);
            var s: u32 = undefined;
            if (self.numStats(c) != 1) {
                s = self.stats(c);
                while (self.sSym(s) != fsym) s += 6;
            } else s = c + 2;
            const succ = self.sSucc(s);
            if (succ != up_branch) {
                c = succ;
                if (num_ps == 0) return c;
                break;
            }
            ps[num_ps] = s;
            num_ps += 1;
        }
        const up_sym = self.r8(up_branch);
        const up_succ = up_branch + 1;
        var up_freq: u32 = undefined;
        if (self.numStats(c) == 1) {
            up_freq = self.sFreq(c + 2);
        } else {
            var s = self.stats(c);
            while (self.sSym(s) != up_sym) s += 6;
            const cf: u32 = self.sFreq(s) - 1;
            const s0: u32 = self.summFreq(c) - self.numStats(c) - cf;
            up_freq = 1 + (if (2 * cf <= s0) @as(u32, @intFromBool(5 * cf > s0)) else (2 * cf + 3 * s0 - 1) / (2 * s0));
        }
        while (true) {
            var c1: u32 = undefined;
            if (self.hi_unit != self.lo_unit) {
                self.hi_unit -= UNIT_SIZE;
                c1 = self.hi_unit;
            } else if (self.free_list[0] != 0) {
                c1 = self.removeNode(0);
            } else {
                c1 = self.allocUnitsRare(0);
                if (c1 == 0) return 0;
            }
            self.w16(c1, 1);
            self.w8(c1 + 2, up_sym);
            self.w8(c1 + 3, @truncate(up_freq));
            self.w32(c1 + 4, up_succ);
            self.w32(c1 + 8, c);
            num_ps -= 1;
            self.setSucc(ps[num_ps], c1);
            c = c1;
            if (num_ps == 0) break;
        }
        return c;
    }

    fn updateModel(self: *Ppm) void {
        const fsym = self.sSym(self.found);
        const ffreq = self.sFreq(self.found);
        var f_succ = self.sSucc(self.found);
        if (ffreq < MAX_FREQ / 4 and self.suffix(self.min_ctx) != 0) {
            const c = self.suffix(self.min_ctx);
            if (self.numStats(c) == 1) {
                const s = c + 2;
                if (self.sFreq(s) < 32) self.w8(s + 1, @intCast(self.sFreq(s) + 1));
            } else {
                var s = self.stats(c);
                if (self.sSym(s) != fsym) {
                    while (true) {
                        s += 6;
                        if (self.sSym(s) == fsym) break;
                    }
                    if (self.sFreq(s) >= self.sFreq(s - 6)) {
                        self.swapStates(s, s - 6);
                        s -= 6;
                    }
                }
                if (self.sFreq(s) < MAX_FREQ - 9) {
                    self.w8(s + 1, @intCast(self.sFreq(s) + 2));
                    self.w16(c + 2, @intCast(self.summFreq(c) + 2));
                }
            }
        }
        if (self.order_fall == 0) {
            const nc = self.createSuccessors(true);
            self.min_ctx = nc;
            self.max_ctx = nc;
            if (nc == 0) {
                self.restartModel();
                return;
            }
            self.setSucc(self.found, nc);
            return;
        }
        self.w8(self.text, fsym);
        self.text += 1;
        var successor = self.text;
        if (self.text >= self.units_start) {
            self.restartModel();
            return;
        }
        if (f_succ != 0) {
            if (f_succ <= successor) {
                const cs = self.createSuccessors(false);
                if (cs == 0) {
                    self.restartModel();
                    return;
                }
                f_succ = cs;
            }
            self.order_fall -= 1;
            if (self.order_fall == 0) {
                successor = f_succ;
                if (self.max_ctx != self.min_ctx) self.text -= 1;
            }
        } else {
            self.setSucc(self.found, successor);
            f_succ = self.min_ctx;
        }
        const ns = self.numStats(self.min_ctx);
        const s0: u32 = self.summFreq(self.min_ctx) - ns - (self.sFreq(self.found) - 1);
        var c = self.max_ctx;
        while (c != self.min_ctx) : (c = self.suffix(c)) {
            const ns1 = self.numStats(c);
            if (ns1 != 1) {
                if (ns1 & 1 == 0) {
                    const old_nu = ns1 >> 1;
                    const i = self.u2i(old_nu);
                    if (i != self.u2i(old_nu + 1)) {
                        const ptr = self.allocUnits(i + 1);
                        if (ptr == 0) {
                            self.restartModel();
                            return;
                        }
                        const old_ptr = self.stats(c);
                        std.mem.copyForwards(u8, self.mem[ptr..][0 .. old_nu * UNIT_SIZE], self.mem[old_ptr..][0 .. old_nu * UNIT_SIZE]);
                        self.insertNode(old_ptr, i);
                        self.w32(c + 4, ptr);
                    }
                }
                const sf = self.summFreq(c);
                self.w16(c + 2, @intCast(sf + @as(u32, @intFromBool(2 * ns1 < ns)) + 2 * (@as(u32, @intFromBool(4 * ns1 <= ns)) & @as(u32, @intFromBool(sf <= 8 * ns1)))));
            } else {
                const s = self.allocUnits(0);
                if (s == 0) {
                    self.restartModel();
                    return;
                }
                self.copyState(s, c + 2);
                self.w32(c + 4, s);
                var fr = self.sFreq(s);
                if (fr < MAX_FREQ / 4 - 1) fr <<= 1 else fr = MAX_FREQ - 4;
                self.w8(s + 1, @intCast(fr));
                self.w16(c + 2, @intCast(fr + self.init_esc + @as(u32, @intFromBool(ns > 3))));
            }
            var cf: u32 = 2 * self.sFreq(self.found) * (self.summFreq(c) + 6);
            const sfq: u32 = s0 + self.summFreq(c);
            if (cf < 6 * sfq) {
                cf = 1 + @as(u32, @intFromBool(cf > sfq)) + @as(u32, @intFromBool(cf >= 4 * sfq));
                self.w16(c + 2, @intCast(self.summFreq(c) + 3));
            } else {
                cf = 4 + @as(u32, @intFromBool(cf >= 9 * sfq)) + @as(u32, @intFromBool(cf >= 12 * sfq)) + @as(u32, @intFromBool(cf >= 15 * sfq));
                self.w16(c + 2, @intCast(self.summFreq(c) + cf));
            }
            const s = self.stats(c) + ns1 * 6;
            self.setSucc(s, successor);
            self.w8(s, fsym);
            self.w8(s + 1, @intCast(cf));
            self.w16(c, @intCast(ns1 + 1));
        }
        self.max_ctx = f_succ;
        self.min_ctx = f_succ;
    }

    fn rescale(self: *Ppm) void {
        const mc = self.min_ctx;
        const st = self.stats(mc);
        var s = self.found;
        if (s != st) {
            var tmp: [6]u8 = undefined;
            @memcpy(&tmp, self.mem[s..][0..6]);
            while (true) {
                self.copyState(s, s - 6);
                s -= 6;
                if (s == st) break;
            }
            @memcpy(self.mem[s..][0..6], &tmp);
        }
        var esc_freq: u32 = self.summFreq(mc) - self.sFreq(s);
        const adder: u32 = @intFromBool(self.order_fall != 0);
        self.w8(s + 1, @intCast((self.sFreq(s) + 4 + adder) >> 1));
        var sum_freq: u32 = self.sFreq(s);
        var i: u32 = self.numStats(mc) - 1;
        while (true) {
            s += 6;
            esc_freq -%= self.sFreq(s);
            self.w8(s + 1, @intCast((self.sFreq(s) + adder) >> 1));
            sum_freq += self.sFreq(s);
            if (self.sFreq(s) > self.sFreq(s - 6)) {
                var s1 = s;
                var tmp: [6]u8 = undefined;
                @memcpy(&tmp, self.mem[s1..][0..6]);
                const tfreq: u32 = tmp[1];
                while (true) {
                    self.copyState(s1, s1 - 6);
                    s1 -= 6;
                    if (s1 == st or tfreq <= self.sFreq(s1 - 6)) break;
                }
                @memcpy(self.mem[s1..][0..6], &tmp);
            }
            i -= 1;
            if (i == 0) break;
        }
        if (self.sFreq(s) == 0) {
            const num_stats = self.numStats(mc);
            var cnt: u32 = 0;
            while (true) {
                cnt += 1;
                s -= 6;
                if (self.sFreq(s) != 0) break;
            }
            esc_freq += cnt;
            const new_ns = num_stats - cnt;
            self.w16(mc, @intCast(new_ns));
            if (new_ns == 1) {
                var tmp: [6]u8 = undefined;
                @memcpy(&tmp, self.mem[st..][0..6]);
                var f: u32 = tmp[1];
                while (true) {
                    f -= f >> 1;
                    esc_freq >>= 1;
                    if (esc_freq <= 1) break;
                }
                tmp[1] = @intCast(f);
                self.insertNode(st, self.u2i((num_stats + 1) >> 1));
                self.found = mc + 2;
                @memcpy(self.mem[self.found..][0..6], &tmp);
                return;
            }
            const n0 = (num_stats + 1) >> 1;
            const n1 = (new_ns + 1) >> 1;
            if (n0 != n1) self.w32(mc + 4, self.shrinkUnits(st, n0, n1));
        }
        self.w16(mc + 2, @intCast(sum_freq + esc_freq - (esc_freq >> 1)));
        self.found = self.stats(mc);
    }

    fn makeEscFreq(self: *Ppm, num_masked: u32, esc_freq: *u32) u32 {
        const mc = self.min_ctx;
        const ns = self.numStats(mc);
        if (ns != 256) {
            const non_masked = ns - num_masked;
            const idx: u32 = @as(u32, self.ns2indx[non_masked - 1]) * 16 +
                @as(u32, @intFromBool(non_masked < self.numStats(self.suffix(mc)) - ns)) +
                2 * @as(u32, @intFromBool(self.summFreq(mc) < 11 * ns)) +
                4 * @as(u32, @intFromBool(num_masked > non_masked)) +
                self.hi_bits_flag;
            const see = &self.see[idx];
            const r: u32 = see.summ >> @intCast(see.shift);
            see.summ -%= @intCast(r);
            esc_freq.* = r + @intFromBool(r == 0);
            return idx;
        }
        esc_freq.* = 1;
        return 400;
    }
    inline fn seePtr(self: *Ppm, idx: u32) *See {
        return if (idx == 400) &self.dummy_see else &self.see[idx];
    }

    fn nextContext(self: *Ppm) void {
        const c = self.sSucc(self.found);
        if (self.order_fall == 0 and c > self.text) {
            self.min_ctx = c;
            self.max_ctx = c;
        } else self.updateModel();
    }
    fn update1(self: *Ppm) void {
        var s = self.found;
        self.w8(s + 1, @intCast(self.sFreq(s) + 4));
        self.w16(self.min_ctx + 2, @intCast(self.summFreq(self.min_ctx) + 4));
        if (self.sFreq(s) > self.sFreq(s - 6)) {
            self.swapStates(s, s - 6);
            s -= 6;
            self.found = s;
            if (self.sFreq(s) > MAX_FREQ) self.rescale();
        }
        self.nextContext();
    }
    fn update1_0(self: *Ppm) void {
        self.prev_success = @intFromBool(2 * self.sFreq(self.found) > self.summFreq(self.min_ctx));
        self.run_length += @intCast(self.prev_success);
        self.w16(self.min_ctx + 2, @intCast(self.summFreq(self.min_ctx) + 4));
        const nf = self.sFreq(self.found) + 4;
        self.w8(self.found + 1, @truncate(nf));
        if (nf > MAX_FREQ) self.rescale();
        self.nextContext();
    }
    fn updateBin(self: *Ppm) void {
        const f = self.sFreq(self.found);
        self.w8(self.found + 1, @intCast(f + @intFromBool(f < 128)));
        self.prev_success = 1;
        self.run_length += 1;
        self.nextContext();
    }
    fn update2(self: *Ppm) void {
        self.w16(self.min_ctx + 2, @intCast(self.summFreq(self.min_ctx) + 4));
        const nf = self.sFreq(self.found) + 4;
        self.w8(self.found + 1, @truncate(nf));
        if (nf > MAX_FREQ) self.rescale();
        self.run_length = self.init_rl;
        self.updateModel();
    }

    // ---- range coder (RAR flavour) ----
    fn normalize(self: *Ppm, bi: *rc.BitIn) void {
        while (true) {
            if ((self.low ^ (self.low +% self.range)) >= TOP) {
                if (self.range >= BOT) break;
                self.range = (0 -% self.low) & (BOT - 1);
            }
            self.code = (self.code << 8) | @as(u32, @intCast(bi.bits(8)));
            self.range <<= 8;
            self.low <<= 8;
        }
    }
    inline fn threshold(self: *Ppm, total: u32) u32 {
        self.range /= total;
        return (self.code -% self.low) / self.range;
    }
    inline fn decode(self: *Ppm, bi: *rc.BitIn, start: u32, size: u32) void {
        self.low +%= start *% self.range;
        self.range *%= size;
        self.normalize(bi);
    }

    pub fn decodeInit(self: *Ppm, bi: *rc.BitIn, esc: *u8) bool {
        const flags: u32 = @intCast(bi.bits(8));
        const reset = flags & 0x20 != 0;
        var max_mb: u32 = 0;
        if (reset) max_mb = @intCast(bi.bits(8)) else if (self.mem.len == 0) return false;
        if (flags & 0x40 != 0) esc.* = @intCast(bi.bits(8));
        self.code = 0;
        self.low = 0;
        self.range = 0xffffffff;
        var i: usize = 0;
        while (i < 4) : (i += 1) self.code = (self.code << 8) | @as(u32, @intCast(bi.bits(8)));
        if (reset) {
            var order: u32 = (flags & 0x1f) + 1;
            if (order > 16) order = 16 + (order - 16) * 3;
            if (order == 1) return false;
            const size: u32 = (max_mb + 1) << 20;
            if (self.mem.len != 0) u.alloc.free(self.mem);
            self.size = size;
            self.align_offset = 4 - (size & 3);
            self.mem = u.alloc.alloc(u8, self.align_offset + size + UNIT_SIZE) catch return false;
            self.construct();
            self.max_order = order;
            self.restartModel();
            self.dummy_see = .{ .shift = PERIOD_BITS, .summ = 0, .count = 64 };
            self.ready = true;
        }
        return self.ready;
    }

    /// returns the next byte, or -1 at the end of the PPM data / on error
    pub fn decodeChar(self: *Ppm, bi: *rc.BitIn) i32 {
        if (self.min_ctx <= self.text or self.min_ctx >= self.mem.len) return -1;
        var mc = self.min_ctx;
        if (self.numStats(mc) != 1) {
            var s = self.stats(mc);
            const count = self.threshold(self.summFreq(mc));
            var hi_cnt: u32 = self.sFreq(s);
            if (count < hi_cnt) {
                self.decode(bi, 0, hi_cnt);
                self.found = s;
                const sym = self.sSym(s);
                self.update1_0();
                return sym;
            }
            self.prev_success = 0;
            var i: u32 = self.numStats(mc) - 1;
            while (true) {
                s += 6;
                hi_cnt += self.sFreq(s);
                if (hi_cnt > count) {
                    self.decode(bi, hi_cnt - self.sFreq(s), self.sFreq(s));
                    self.found = s;
                    const sym = self.sSym(s);
                    self.update1();
                    return sym;
                }
                i -= 1;
                if (i == 0) break;
            }
            if (count >= self.summFreq(mc)) return -1;
            self.hi_bits_flag = self.hb2flag[self.sSym(self.found)];
            self.decode(bi, hi_cnt, self.summFreq(mc) - hi_cnt);
            @memset(&self.char_mask, 0xff);
            self.char_mask[self.sSym(s)] = 0;
            i = self.numStats(mc) - 1;
            while (true) {
                s -= 6;
                self.char_mask[self.sSym(s)] = 0;
                i -= 1;
                if (i == 0) break;
            }
        } else {
            const one = mc + 2;
            self.hi_bits_flag = self.hb2flag[self.sSym(self.found)];
            const row = self.sFreq(one) - 1;
            const col: u32 = self.prev_success + self.ns2bsindx[self.numStats(self.suffix(mc)) - 1] + self.hi_bits_flag + 2 * @as(u32, self.hb2flag[self.sSym(one)]) + @as(u32, @intCast((self.run_length >> 26) & 0x20));
            const prob = &self.bin_summ[row][col];
            // binary decision with total 2^14
            self.range >>= INT_BITS + PERIOD_BITS;
            const count = (self.code -% self.low) / self.range;
            if (count < prob.*) {
                self.decode(bi, 0, prob.*);
                prob.* = prob.* + (1 << INT_BITS) - getMean(prob.*);
                self.found = one;
                const sym = self.sSym(one);
                self.updateBin();
                return sym;
            }
            self.decode(bi, prob.*, BIN_SCALE - prob.*);
            prob.* = prob.* - getMean(prob.*);
            self.init_esc = exp_escape[prob.* >> 10];
            @memset(&self.char_mask, 0xff);
            self.char_mask[self.sSym(one)] = 0;
            self.prev_success = 0;
        }
        while (true) {
            var ps: [256]u32 = undefined;
            const num_masked = self.numStats(mc);
            while (true) {
                self.order_fall += 1;
                const sf = self.suffix(mc);
                if (sf == 0) return -1;
                mc = sf;
                self.min_ctx = mc;
                if (self.numStats(mc) != num_masked) break;
            }
            var hi_cnt: u32 = 0;
            var s = self.stats(mc);
            var i: u32 = 0;
            const num = self.numStats(mc) - num_masked;
            while (i != num) {
                const k = self.char_mask[self.sSym(s)];
                if (k != 0) {
                    hi_cnt += self.sFreq(s);
                    ps[i] = s;
                    i += 1;
                }
                s += 6;
            }
            var freq_sum: u32 = 0;
            const see_idx = self.makeEscFreq(num_masked, &freq_sum);
            freq_sum += hi_cnt;
            const count = self.threshold(freq_sum);
            if (count < hi_cnt) {
                var k: usize = 0;
                var h: u32 = self.sFreq(ps[0]);
                while (h <= count) {
                    k += 1;
                    h += self.sFreq(ps[k]);
                }
                s = ps[k];
                self.decode(bi, h - self.sFreq(s), self.sFreq(s));
                const see = self.seePtr(see_idx);
                if (see.shift < PERIOD_BITS) {
                    see.count -%= 1;
                    if (see.count == 0) {
                        see.summ = see.summ << 1;
                        see.count = @truncate(@as(u32, 3) << @intCast(see.shift));
                        see.shift += 1;
                    }
                }
                self.found = s;
                const sym = self.sSym(s);
                self.update2();
                return sym;
            }
            if (count >= freq_sum) return -1;
            self.decode(bi, hi_cnt, freq_sum - hi_cnt);
            const see = self.seePtr(see_idx);
            see.summ +%= @truncate(freq_sum);
            while (i > 0) {
                i -= 1;
                self.char_mask[self.sSym(ps[i])] = 0;
            }
            mc = self.min_ctx;
        }
    }
};

inline fn getMean(prob: u16) u16 {
    return @intCast((@as(u32, prob) + (1 << (PERIOD_BITS - 2))) >> PERIOD_BITS);
}
