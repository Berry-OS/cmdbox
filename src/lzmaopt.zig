// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// LZMA: which symbols cost the fewest bits. A binary tree finds, for every position, the nearest
// match of each length; prices taken from the current model then give the cheapest way through
// the next (up to 4096) bytes.
const std = @import("std");
const u = @import("util.zig");
const lz = @import("lzmacodec.zig");

const MATCH_MAX = lz.MATCH_MAX;
const LenProbs = lz.LenProbs;
const OPTS = 4096;
/// Input that has to follow the position asked for, unless it is the end.
pub const reach = OPTS + MATCH_MAX + 16;
const infinity: u32 = 1 << 30;

/// `back`: 0-3 = that repeated distance, 4 + distance = a match, `literal` = one byte.
pub const Symbol = struct { back: u32, len: u32 };
pub const literal: u32 = 0xFFFFFFFF;

// ---------------------------------------------------------------- prices, in 1/16 bit
const bit_price: [128]u8 = blk: {
    @setEvalBranchQuota(20000);
    var t: [128]u8 = undefined;
    for (&t, 0..) |*x, i| {
        var w: u32 = i * 16 + 8;
        var bits: u32 = 0;
        for (0..4) |_| {
            w *= w;
            bits <<= 1;
            while (w >= 1 << 16) {
                w >>= 1;
                bits += 1;
            }
        }
        x.* = (11 << 4) - 15 - bits;
    }
    break :blk t;
};
inline fn price0(p: u16) u32 {
    return bit_price[p >> 4];
}
inline fn price1(p: u16) u32 {
    return bit_price[(2048 - @as(u32, p)) >> 4];
}
inline fn price(p: u16, b: u32) u32 {
    return bit_price[((p ^ (0 -% b & 0x7FF)) >> 4)];
}
fn treePrice(probs: []const u16, bits: u5, sym: u32) u32 {
    var s = sym | (@as(u32, 1) << bits);
    var sum: u32 = 0;
    while (s > 1) {
        const b = s & 1;
        s >>= 1;
        sum += price(probs[s], b);
    }
    return sum;
}
fn revTreePrice(probs: []const u16, base: usize, bits: u5, sym: u32) u32 {
    var sum: u32 = 0;
    var m: u32 = 1;
    for (0..bits) |i| {
        const b = (sym >> @intCast(i)) & 1;
        sum += price(probs[base + m], b);
        m = (m << 1) | b;
    }
    return sum;
}

const LenPrices = struct {
    table: [lz.POS_STATES_MAX][MATCH_MAX + 1]u32 = undefined,
    left: [lz.POS_STATES_MAX]u32 = @splat(0), // symbols until the prices get updated

    fn update(self: *LenPrices, lp: *const LenProbs, ps: usize, longest: usize) void {
        const t = &self.table[ps];
        const a = price0(lp.choice);
        const b = price1(lp.choice);
        for (0..8) |i| t[2 + i] = a + treePrice(&lp.low[ps], 3, @intCast(i));
        for (0..8) |i| t[10 + i] = b + price0(lp.choice2) + treePrice(&lp.mid[ps], 3, @intCast(i));
        const c = b + price1(lp.choice2);
        for (18..@max(longest, 18) + 1) |l| t[l] = c + treePrice(&lp.high, 8, @intCast(l - 18));
        self.left[ps] = @intCast(longest);
    }
};

fn afterLiteral(st: u8) u8 {
    return if (st < 4) 0 else if (st < 10) st - 3 else st - 6;
}
fn afterMatch(st: u8) u8 {
    return if (st < 7) 7 else 10;
}
fn afterRep(st: u8) u8 {
    return if (st < 7) 8 else 11;
}
fn afterShortRep(st: u8) u8 {
    return if (st < 7) 9 else 11;
}

/// The cheapest known way to a position.
const Node = struct {
    price: u32,
    prev: u32, // where the last symbol started
    back: u32, // ... and which one it was
    // the last step may be several symbols: [something at prev2,] a literal, a match
    literal_before: bool,
    two_before: bool,
    prev2: u32,
    back2: u32,
    state: u8,
    reps: [4]u32,

    inline fn set(n: *Node, p: u32, prev: usize, back: u32) void {
        n.price = p;
        n.prev = @intCast(prev);
        n.back = back;
        n.literal_before = false;
    }
};

const Match = struct { len: u32, dist: u32 };

pub const Parser = struct {
    nice: usize,
    depth: usize,
    // match finder: positions are those of the encoder's data, -1 = none
    head2: []i32,
    head3: []i32,
    head4: []i32,
    sons: []i32,
    shift: u5,
    mask: usize,
    base: usize = 0, // what to add for the place in `sons`
    next: usize = 0, // first position that is not in the trees yet
    found: [MATCH_MAX + 1]Match = undefined,
    nfound: usize = 0,
    // the way that was chosen
    nodes: [OPTS + MATCH_MAX]Node = undefined,
    at: usize = 0,
    end: usize = 0,
    match_len: LenPrices = .{},
    rep_len: LenPrices = .{},
    slot_price: [4][64]u32 = undefined,
    dist_price: [4][128]u32 = undefined,
    align_price: [16]u32 = undefined,
    dists_left: u32 = 0,

    pub fn create(nice: usize, depth: usize, size: usize, dict: usize) lz.Error!*Parser {
        const p = u.alloc.create(Parser) catch return error.NoMem;
        var bits: u5 = 16;
        while (bits < 24 and (@as(usize, 1) << bits) < size) bits += 1;
        var places: usize = 1 << 12;
        while (places < @min(size, dict)) places <<= 1;
        p.* = .{ .nice = nice, .depth = depth, .head2 = &.{}, .head3 = &.{}, .head4 = &.{}, .sons = &.{}, .shift = @intCast(32 - @as(u6, bits)), .mask = places - 1 };
        errdefer p.destroy();
        for ([_]*[]i32{ &p.head2, &p.head3, &p.head4, &p.sons }, [_]usize{ 1 << 10, 1 << 16, @as(usize, 1) << bits, 2 * places }) |t, n| {
            t.* = u.alloc.alloc(i32, n) catch return error.NoMem;
            if (t != &p.sons) @memset(t.*, -1); // sons are written before they are read
        }
        return p;
    }
    pub fn destroy(p: *Parser) void {
        for ([_][]i32{ p.head2, p.head3, p.head4, p.sons }) |t| if (t.len > 0) u.alloc.free(t);
        u.alloc.destroy(p);
    }
    /// The data moved down by `delta`.
    pub fn slide(p: *Parser, delta: usize) void {
        const d: i32 = @intCast(delta);
        p.base = (p.base + delta) & p.mask;
        p.next -= delta;
        for ([_][]i32{ p.head2, p.head3, p.head4, p.sons }) |t| for (t) |*x| {
            x.* = @max(x.*, d - 1) -% d;
        };
    }
    /// The model starts afresh: what was planned is no longer valid.
    pub fn forget(p: *Parser) void {
        p.at = 0;
        p.end = 0;
        p.dists_left = 0;
        p.match_len.left = @splat(0);
        p.rep_len.left = @splat(0);
    }

    // ---------------------------------------------------------------- match finder
    /// Puts the position `next` into its tree; with `collect`, `found` gets ever longer matches.
    fn insert(p: *Parser, data: []const u8, reach_back: usize, comptime collect: bool) void {
        const pos = p.next;
        p.next += 1;
        var n: usize = 0;
        defer if (collect) {
            p.nfound = n;
        };
        const rest = data.len - pos;
        if (rest < 4) return;
        const limit = @min(p.nice, rest);
        const v = std.mem.readInt(u32, data[pos..][0..4], .little);
        const h2 = &p.head2[((v & 0xFFFF) *% 2654435761) >> 22];
        const h3 = &p.head3[((v & 0xFFFFFF) *% 2654435761) >> 16];
        const h4 = &p.head4[(v *% 2654435761) >> p.shift];
        const c2 = h2.*;
        const c3 = h3.*;
        var cand = h4.*;
        const me: i32 = @intCast(pos);
        h2.* = me;
        h3.* = me;
        h4.* = me;
        // a place in `sons` is good for mask + 1 positions
        const lowest: i32 = @intCast((pos + 1) -| @min(p.mask + 1, reach_back));

        var best: usize = 1;
        if (collect) {
            for ([_]i32{ c2, c3 }, 0..) |c, k| {
                if (c < lowest or (k == 1 and c == c2)) continue;
                const l = lz.common(data, @intCast(c), pos, limit);
                if (l > best) {
                    best = l;
                    p.found[n] = .{ .len = @intCast(l), .dist = @intCast(me - c - 1) };
                    n += 1;
                }
            }
            // the tree finds nothing new among the short ones
            if (best < limit) best = @max(best, 3);
        }
        const sons = p.sons;
        const place = 2 * ((pos + p.base) & p.mask);
        var larger = &sons[place + 1];
        var smaller = &sons[place];
        var len_l: usize = 0;
        var len_s: usize = 0;
        var depth = p.depth;
        while (cand >= lowest and depth > 0) : (depth -= 1) {
            const c: usize = @intCast(cand);
            const pair = sons[2 * ((c + p.base) & p.mask) ..][0..2];
            var l = @min(len_l, len_s);
            if (data[c + l] == data[pos + l]) {
                l = l + 1 + lz.common(data, c + l + 1, pos + l + 1, limit - l - 1);
                if (collect and l > best) {
                    best = l;
                    p.found[n] = .{ .len = @intCast(l), .dist = @intCast(me - cand - 1) };
                    n += 1;
                }
                if (l == limit) {
                    smaller.* = pair[0];
                    larger.* = pair[1];
                    return;
                }
            }
            if (data[c + l] < data[pos + l]) {
                smaller.* = cand;
                smaller = &pair[1];
                cand = pair[1];
                len_s = l;
            } else {
                larger.* = cand;
                larger = &pair[0];
                cand = pair[0];
                len_l = l;
            }
        }
        smaller.* = -1;
        larger.* = -1;
    }
    fn search(p: *Parser, data: []const u8, dict: usize) usize {
        const pos = p.next;
        p.insert(data, dict, true);
        if (p.nfound == 0) return 0;
        const m = &p.found[p.nfound - 1];
        if (m.len == p.nice) {
            // the search ended there, the match may not
            const max = @min(MATCH_MAX, data.len - pos);
            m.len += @intCast(lz.common(data, pos + m.len - m.dist - 1, pos + m.len, max - m.len));
        }
        return m.len;
    }
    fn skipTo(p: *Parser, data: []const u8, dict: usize, pos: usize) void {
        while (p.next < pos) p.insert(data, dict, false);
    }

    // ---------------------------------------------------------------- prices
    fn updateDists(p: *Parser, m: *const lz.Model) void {
        for (0..4) |ls| {
            const sp = &p.slot_price[ls];
            for (sp, 0..) |*x, slot| {
                x.* = treePrice(&m.pos_slot[ls], 6, @intCast(slot));
                if (slot >= 14) x.* += @as(u32, @intCast((slot >> 1) - 1 - 4)) << 4;
            }
            for (&p.dist_price[ls], 0..) |*x, d| {
                const slot = lz.distSlot(@intCast(d));
                x.* = sp[slot];
                if (slot >= 4) {
                    const nd: u5 = @intCast((slot >> 1) - 1);
                    const base = (2 | (slot & 1)) << nd;
                    x.* += revTreePrice(&m.pos_special, base - slot, nd, @as(u32, @intCast(d)) - base);
                }
            }
        }
        for (&p.align_price, 0..) |*x, i| x.* = revTreePrice(&m.align_, 0, 4, @intCast(i));
        p.dists_left = 64;
    }
    /// To be called for every symbol that was written.
    pub fn wrote(p: *Parser, s: Symbol, pos_state: usize) void {
        if (s.back == literal or s.len == 1) return;
        const t = if (s.back < 4) &p.rep_len else &p.match_len;
        t.left[pos_state] -|= 1;
        if (s.back >= 4) p.dists_left -|= 1;
    }
    inline fn distLenPrice(p: *const Parser, dist: u32, len: usize, ps: usize) u32 {
        const ls = @min(len - 2, 3);
        const d = if (dist < 128) p.dist_price[ls][dist] else p.slot_price[ls][lz.distSlot(dist)] + p.align_price[dist & 15];
        return d + p.match_len.table[ps][len];
    }
    inline fn repPrice(m: *const lz.Model, i: usize, st: u8, ps: usize) u32 {
        if (i == 0) return price0(m.is_rep_g0[st]) + price1(m.is_rep0_long[st][ps]);
        const a = price1(m.is_rep_g0[st]);
        if (i == 1) return a + price0(m.is_rep_g1[st]);
        return a + price1(m.is_rep_g1[st]) + price(m.is_rep_g2[st], @intCast(i - 2));
    }
    fn literalPrice(m: *const lz.Model, pid: u64, prev: u8, byte: u32, match_byte: ?u8) u32 {
        const probs = m.literalProbs(pid, prev);
        if (match_byte) |mb| {
            var sum: u32 = 0;
            var offs: u32 = 0x100;
            var sym = byte | 0x100;
            var mm: u32 = mb;
            while (sym < 0x10000) {
                mm <<= 1;
                sum += price(probs[offs + (mm & offs) + (sym >> 8)], (sym >> 7) & 1);
                sym <<= 1;
                offs &= ~(mm ^ sym);
            }
            return sum;
        }
        return treePrice(probs, 8, byte);
    }

    // ---------------------------------------------------------------- the way through
    fn pop(p: *Parser) Symbol {
        const n = &p.nodes[p.at];
        const s = Symbol{ .back = n.back, .len = n.prev - @as(u32, @intCast(p.at)) };
        p.at = n.prev;
        return s;
    }
    /// Turn the links around, so that they lead from the start to `last`.
    fn settle(p: *Parser, last: usize) Symbol {
        const o = &p.nodes;
        p.end = last;
        var cur: u32 = @intCast(last);
        var from = o[cur].prev;
        var back = o[cur].back;
        while (true) {
            if (o[cur].literal_before) {
                o[from].back = literal;
                o[from].literal_before = false;
                const before = from - 1;
                if (o[cur].two_before) {
                    // the symbol before that literal; its entry is read in the next round
                    o[before].literal_before = false;
                    o[before].prev = o[cur].prev2;
                    o[before].back = o[cur].back2;
                }
                // `from` came from `before`, by a literal
                o[from].prev = before;
            }
            const start = from;
            const b = back;
            back = o[start].back;
            from = o[start].prev;
            o[start].back = b;
            o[start].prev = cur;
            cur = start;
            if (cur == 0) break;
        }
        p.at = 0;
        return p.pop();
    }

    /// The symbol for `pos`, the position after the one returned last.
    pub fn symbol(p: *Parser, m: *const lz.Model, data: []const u8, pos: usize, base: u64, dict: usize) Symbol {
        if (p.at != p.end) return p.pop();
        p.at = 0;
        p.end = 0;
        const one = Symbol{ .back = literal, .len = 1 };
        const pb_mask = (@as(u64, 1) << @intCast(m.props.pb)) - 1;
        const pid = base + pos;
        const longest = if (p.next == pos)
            p.search(data, dict)
        else if (p.next == pos + 1) (if (p.nfound > 0) p.found[p.nfound - 1].len else 0) else blk: {
            p.nfound = 0; // only after forget()
            break :blk 0;
        };
        const avail = @min(data.len - pos, MATCH_MAX);
        if (avail < 2 or pid == 0) return one;

        if (p.dists_left == 0) p.updateDists(m);
        for (0..@intCast(pb_mask + 1)) |ps| {
            if (p.match_len.left[ps] == 0) p.match_len.update(&m.len, ps, p.nice);
            if (p.rep_len.left[ps] == 0) p.rep_len.update(&m.rep_len, ps, p.nice);
        }
        var rep_lens: [4]usize = undefined;
        var rep_best: usize = 0;
        for (m.reps, 0..) |r, i| {
            const d = @as(usize, r) + 1;
            rep_lens[i] = if (d > pid or d > dict) 0 else lz.common(data, pos - d, pos, avail);
            if (rep_lens[i] > rep_lens[rep_best]) rep_best = i;
        }
        if (rep_lens[rep_best] >= p.nice) {
            p.skipTo(data, dict, pos + rep_lens[rep_best]);
            return .{ .back = @intCast(rep_best), .len = @intCast(rep_lens[rep_best]) };
        }
        if (longest >= p.nice) {
            p.skipTo(data, dict, pos + longest);
            return .{ .back = p.found[p.nfound - 1].dist + 4, .len = @intCast(longest) };
        }

        const o = &p.nodes;
        const rep0 = @as(usize, m.reps[0]) + 1;
        const byte = data[pos];
        const same = rep0 <= pid and rep0 <= dict and data[pos - rep0] == byte;
        if (longest < 2 and !same and rep_lens[rep_best] < 2) return one;
        {
            const st = m.state;
            const ps: usize = @intCast(pid & pb_mask);
            o[0].state = st;
            o[0].reps = m.reps;
            o[0].literal_before = false;
            o[1].set(price0(m.is_match[st][ps]) + literalPrice(m, pid, data[pos - 1], byte, if (st >= 7) data[pos - rep0] else null), 0, literal);
            const match_price = price1(m.is_match[st][ps]);
            const rep_price = match_price + price1(m.is_rep[st]);
            if (same) {
                const c = rep_price + price0(m.is_rep_g0[st]) + price0(m.is_rep0_long[st][ps]);
                if (c < o[1].price) o[1].set(c, 0, 0);
            }
            const end = @max(longest, rep_lens[rep_best]);
            if (end < 2) return .{ .back = o[1].back, .len = 1 };
            for (o[2 .. end + 1]) |*n| n.price = infinity;
            for (rep_lens, 0..) |rl, i| {
                if (rl < 2) continue;
                const c = rep_price + repPrice(m, i, st, ps);
                for (2..rl + 1) |l| {
                    const t = c + p.rep_len.table[ps][l];
                    if (t < o[l].price) o[l].set(t, 0, @intCast(i));
                }
            }
            const normal = match_price + price0(m.is_rep[st]);
            var l = if (rep_lens[0] >= 2) rep_lens[0] + 1 else 2;
            for (p.found[0..p.nfound]) |f| while (l <= f.len) : (l += 1) {
                const t = normal + p.distLenPrice(f.dist, l, ps);
                if (t < o[l].price) o[l].set(t, 0, f.dist + 4);
            };
            p.end = end;
        }

        var end = p.end;
        var cur: usize = 1;
        while (cur < end) : (cur += 1) {
            // found[] stays for the next call if the way ends here
            var len: usize = 0;
            if (p.next > pos + cur) p.nfound = 0 else len = p.search(data, dict); // already in the trees: after forget()
            if (len >= p.nice) break;
            end = p.extend(m, data, pos + cur, base, cur, end, len, pb_mask);
        }
        return p.settle(cur);
    }

    fn open(p: *Parser, end: *usize, to: usize) void {
        while (end.* < to) {
            end.* += 1;
            p.nodes[end.*].price = infinity;
        }
    }

    /// Everything that can follow on the cheapest way to `cur`; returns how far it goes now.
    fn extend(p: *Parser, m: *const lz.Model, data: []const u8, pos: usize, base: u64, cur: usize, end_in: usize, longest: usize, pb_mask: u64) usize {
        const o = &p.nodes;
        var end = end_in;
        const me = &o[cur];
        // state and distances after the way to here
        var from: usize = me.prev;
        var st: u8 = undefined;
        if (me.literal_before) {
            from -= 1;
            if (me.two_before) {
                st = o[me.prev2].state;
                st = if (me.back2 < 4) afterRep(st) else afterMatch(st);
            } else st = o[from].state;
            st = afterLiteral(st);
        } else st = o[from].state;
        var reps: [4]u32 = undefined;
        if (me.prev == cur - 1 and !me.literal_before) {
            st = if (me.back == 0) afterShortRep(st) else afterLiteral(st);
            reps = o[from].reps;
        } else {
            var back = me.back;
            if (me.literal_before and me.two_before) {
                from = me.prev2;
                back = me.back2;
                st = afterRep(st);
            } else st = if (back < 4) afterRep(st) else afterMatch(st);
            const old = &o[from].reps;
            if (back < 4) {
                reps[0] = old[back];
                var k: usize = 1;
                for (old, 0..) |r, i| if (i != back) {
                    reps[k] = r;
                    k += 1;
                };
            } else reps = .{ back - 4, old[0], old[1], old[2] };
        }
        me.state = st;
        me.reps = reps;

        const here = me.price;
        const pid = base + pos;
        const ps: usize = @intCast(pid & pb_mask);
        const byte = data[pos];
        const rep0 = @as(usize, reps[0]) + 1;
        const match_byte = data[pos - rep0];
        const literal_cost = here + price0(m.is_match[st][ps]) + literalPrice(m, pid, data[pos - 1], byte, if (st >= 7) match_byte else null);
        const following = &o[cur + 1];
        var next_is_literal = false;
        if (literal_cost < following.price) {
            following.set(literal_cost, cur, literal);
            next_is_literal = true;
        }
        const match_price = here + price1(m.is_match[st][ps]);
        const rep_price = match_price + price1(m.is_rep[st]);
        if (match_byte == byte and !(following.prev < cur and following.back == 0)) {
            const c = rep_price + price0(m.is_rep_g0[st]) + price0(m.is_rep0_long[st][ps]);
            if (c <= following.price) {
                following.set(c, cur, 0);
                next_is_literal = true;
            }
        }
        const full = @min(data.len - pos, OPTS - 1 - cur);
        if (full < 2) return end;
        const avail = @min(full, p.nice);

        // a literal, then the last distance again
        if (!next_is_literal and match_byte != byte) {
            const l = lz.common(data, pos + 1 - rep0, pos + 1, @min(full - 1, p.nice));
            if (l >= 2) p.again(m, &end, literal_cost, afterLiteral(st), pid + 1, pb_mask, cur + 1, l, false, 0, 0);
        }

        var start: usize = 2;
        for (reps, 0..) |r, i| {
            const d = @as(usize, r) + 1;
            const l = lz.common(data, pos - d, pos, avail);
            if (l < 2) continue;
            p.open(&end, cur + l);
            const c = rep_price + repPrice(m, i, st, ps);
            for (2..l + 1) |k| {
                const t = c + p.rep_len.table[ps][k];
                const n = &o[cur + k];
                if (t < n.price) n.set(t, cur, @intCast(i));
            }
            if (i == 0) start = l + 1;
            p.afterwards(m, data, &end, c + p.rep_len.table[ps][l], afterRep(st), pos, base, pb_mask, cur, l, d, full, @intCast(i));
        }

        // matches
        var n = p.nfound;
        var len = longest;
        if (len > avail) {
            len = avail;
            n = 0;
            while (p.found[n].len < len) n += 1;
            p.found[n].len = @intCast(len);
            n += 1;
        }
        if (len < start) return end;
        p.open(&end, cur + len);
        const normal = match_price + price0(m.is_rep[st]);
        var l = start;
        for (p.found[0..n]) |f| {
            while (l <= f.len) : (l += 1) {
                const t = normal + p.distLenPrice(f.dist, l, ps);
                const x = &o[cur + l];
                if (t < x.price) x.set(t, cur, f.dist + 4);
                if (l == f.len) p.afterwards(m, data, &end, t, afterMatch(st), pos, base, pb_mask, cur, l, @as(usize, f.dist) + 1, full, f.dist + 4);
            }
        }
        return end;
    }

    /// After a match of `len` bytes: one literal, then the same distance again.
    fn afterwards(p: *Parser, m: *const lz.Model, data: []const u8, end: *usize, cost: u32, st: u8, pos: usize, base: u64, pb_mask: u64, cur: usize, len: usize, d: usize, full: usize, back: u32) void {
        if (len + 3 > full) return;
        const l = lz.common(data, pos + len + 1 - d, pos + len + 1, @min(full - len - 1, p.nice));
        if (l < 2) return;
        const at = pos + len;
        const ps: usize = @intCast((base + at) & pb_mask);
        const c = cost + price0(m.is_match[st][ps]) + literalPrice(m, base + at, data[at - 1], data[at], data[at - d]);
        p.again(m, end, c, afterLiteral(st), base + at + 1, pb_mask, cur + len + 1, l, true, cur, back);
    }
    fn again(p: *Parser, m: *const lz.Model, end: *usize, cost: u32, st: u8, pid: u64, pb_mask: u64, at: usize, len: usize, two: bool, prev2: usize, back2: u32) void {
        const ps: usize = @intCast(pid & pb_mask);
        const c = cost + price1(m.is_match[st][ps]) + price1(m.is_rep[st]) + repPrice(m, 0, st, ps) + p.rep_len.table[ps][len];
        p.open(end, at + len);
        const n = &p.nodes[at + len];
        if (c < n.price) {
            n.set(c, at, 0);
            n.literal_before = true;
            n.two_before = two;
            n.prev2 = @intCast(prev2);
            n.back2 = back2;
        }
    }
};
