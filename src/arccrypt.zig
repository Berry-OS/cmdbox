// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// arccrypt.zig - archive encryption: ZIP traditional (ZipCrypto), WinZip AES,
// RAR 3/4 (AES-128, SHA-1 key schedule) and RAR 5 (AES-256, PBKDF2-HMAC-SHA256),
// plus password entry.
const std = @import("std");
const u = @import("util.zig");
const linux = std.os.linux;
const aes = std.crypto.core.aes;
const HmacSha1 = std.crypto.auth.hmac.HmacSha1;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub fn randomBytes(buf: []u8) void {
    var done: usize = 0;
    while (done < buf.len) {
        const r = linux.getrandom(buf.ptr + done, buf.len - done, 0);
        if (u.errno(r) == .INTR) continue;
        if (!u.ok(r)) {
            // extremely unlikely; fall back to a time-seeded generator
            var prng = std.Random.DefaultPrng.init(@bitCast(u.nowMonoNanos()));
            prng.random().bytes(buf[done..]);
            return;
        }
        done += r;
    }
}

// ---------------------------------------------------------------
// password entry (no echo) from the controlling terminal
// ---------------------------------------------------------------
pub fn askPassword(prompt: []const u8) ?[]const u8 {
    const f = u.File.open("/dev/tty", .{ .ACCMODE = .RDWR }, 0) orelse return null;
    defer f.close();
    const old = std.posix.tcgetattr(f.fd) catch return null;
    var raw = old;
    raw.lflag.ECHO = false;
    std.posix.tcsetattr(f.fd, .FLUSH, raw) catch return null;
    defer std.posix.tcsetattr(f.fd, .FLUSH, old) catch {};
    _ = f.write(prompt);
    var v = u.Vec(u8).init(u.alloc);
    while (true) {
        var ch: [1]u8 = undefined;
        if (f.read(&ch) != 1) break;
        if (ch[0] == '\n' or ch[0] == '\r') break;
        v.push(ch[0]);
    }
    _ = f.write("\n");
    return v.items;
}

// ---------------------------------------------------------------
// ZIP traditional encryption
// ---------------------------------------------------------------
const crc_table: [256]u32 = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0xedb88320 else c >> 1;
        t[i] = c;
    }
    break :blk t;
};
inline fn crcByte(crc: u32, b: u8) u32 {
    return crc_table[(crc ^ b) & 0xff] ^ (crc >> 8);
}

pub const ZipCrypto = struct {
    k0: u32 = 0x12345678,
    k1: u32 = 0x23456789,
    k2: u32 = 0x34567890,

    pub fn init(pw: []const u8) ZipCrypto {
        var z = ZipCrypto{};
        for (pw) |b| z.update(b);
        return z;
    }
    inline fn update(self: *ZipCrypto, b: u8) void {
        self.k0 = crcByte(self.k0, b);
        self.k1 = (self.k1 +% (self.k0 & 0xff)) *% 134775813 +% 1;
        self.k2 = crcByte(self.k2, @truncate(self.k1 >> 24));
    }
    inline fn stream(self: *const ZipCrypto) u8 {
        const t: u32 = (self.k2 & 0xffff) | 2;
        return @truncate((t *% (t ^ 1)) >> 8);
    }
    pub fn decrypt(self: *ZipCrypto, buf: []u8) void {
        for (buf) |*b| {
            b.* ^= self.stream();
            self.update(b.*);
        }
    }
    pub fn encrypt(self: *ZipCrypto, buf: []u8) void {
        for (buf) |*b| {
            const p = b.*;
            b.* ^= self.stream();
            self.update(p);
        }
    }
};

// ---------------------------------------------------------------
// WinZip AES (AE-1 / AE-2): PBKDF2-HMAC-SHA1(1000), AES-CTR (little-endian counter), HMAC-SHA1-80
// ---------------------------------------------------------------
pub const WzAes = struct {
    bits256: bool,
    enc128: aes.AesEncryptCtx(aes.Aes128) = undefined,
    enc256: aes.AesEncryptCtx(aes.Aes256) = undefined,
    ctr: [16]u8 = [_]u8{0} ** 16,
    ks: [16]u8 = undefined,
    ks_pos: usize = 16,
    mac: HmacSha1 = undefined,
    pwv: [2]u8 = undefined,

    pub fn saltLen(strength: u8) usize {
        return switch (strength) {
            1 => 8,
            3 => 16,
            else => 0,
        };
    }
    /// strength 1 = AES-128, 3 = AES-256 (192-bit keys are not available in the standard library)
    pub fn init(pw: []const u8, salt: []const u8, strength: u8) ?WzAes {
        if (strength != 1 and strength != 3) return null;
        const klen: usize = if (strength == 1) 16 else 32;
        var dk: [66]u8 = undefined;
        std.crypto.pwhash.pbkdf2(dk[0 .. 2 * klen + 2], pw, salt, 1000, HmacSha1) catch return null;
        var w = WzAes{ .bits256 = strength == 3 };
        if (w.bits256) w.enc256 = aes.Aes256.initEnc(dk[0..32].*) else w.enc128 = aes.Aes128.initEnc(dk[0..16].*);
        w.mac = HmacSha1.init(dk[klen .. 2 * klen]);
        w.pwv = dk[2 * klen ..][0..2].*;
        return w;
    }
    fn nextBlock(self: *WzAes) void {
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            self.ctr[i] +%= 1;
            if (self.ctr[i] != 0) break;
        }
        if (self.bits256) self.enc256.encrypt(&self.ks, &self.ctr) else self.enc128.encrypt(&self.ks, &self.ctr);
        self.ks_pos = 0;
    }
    fn xor(self: *WzAes, buf: []u8) void {
        for (buf) |*b| {
            if (self.ks_pos >= 16) self.nextBlock();
            b.* ^= self.ks[self.ks_pos];
            self.ks_pos += 1;
        }
    }
    pub fn decrypt(self: *WzAes, buf: []u8) void {
        self.mac.update(buf);
        self.xor(buf);
    }
    pub fn encrypt(self: *WzAes, buf: []u8) void {
        self.xor(buf);
        self.mac.update(buf);
    }
    pub fn finalMac(self: *WzAes) [10]u8 {
        var full: [20]u8 = undefined;
        self.mac.final(&full);
        return full[0..10].*;
    }
};

// ---------------------------------------------------------------
// RAR
// ---------------------------------------------------------------
pub const CbcKind = enum { aes128, aes256 };

pub const Cbc = struct {
    kind: CbcKind,
    d128: aes.AesDecryptCtx(aes.Aes128) = undefined,
    d256: aes.AesDecryptCtx(aes.Aes256) = undefined,
    iv: [16]u8,

    pub fn init128(key: [16]u8, iv: [16]u8) Cbc {
        return .{ .kind = .aes128, .d128 = aes.Aes128.initDec(key), .iv = iv };
    }
    pub fn init256(key: [32]u8, iv: [16]u8) Cbc {
        return .{ .kind = .aes256, .d256 = aes.Aes256.initDec(key), .iv = iv };
    }
    /// decrypt whole 16-byte blocks in place (the length must be a multiple of 16)
    pub fn decrypt(self: *Cbc, buf: []u8) void {
        var i: usize = 0;
        while (i + 16 <= buf.len) : (i += 16) {
            var ct: [16]u8 = buf[i..][0..16].*;
            var pt: [16]u8 = undefined;
            if (self.kind == .aes128) self.d128.decrypt(&pt, &ct) else self.d256.decrypt(&pt, &ct);
            for (0..16) |k| buf[i + k] = pt[k] ^ self.iv[k];
            self.iv = ct;
        }
    }
};

pub const Rar5Keys = struct { key: [32]u8, hash_key: [32]u8, check: [8]u8 };

fn hmac256(key: []const u8, msg: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    HmacSha256.create(&out, msg, key);
    return out;
}

/// RAR 5 key derivation: PBKDF2-HMAC-SHA256 with 2^lg2 iterations, followed by 16 + 16
/// extra iterations that yield the checksum MAC key and the password check value.
pub fn rar5Kdf(pw: []const u8, salt: [16]u8, lg2: u8) Rar5Keys {
    var s: [20]u8 = undefined;
    @memcpy(s[0..16], &salt);
    s[16] = 0;
    s[17] = 0;
    s[18] = 0;
    s[19] = 1;
    var uu = hmac256(pw, &s);
    var t = uu;
    const count: u64 = @as(u64, 1) << @intCast(@min(lg2, 24));
    var res: Rar5Keys = undefined;
    const rounds = [3]u64{ count - 1, 16, 16 };
    for (0..3) |stage| {
        var j: u64 = 0;
        while (j < rounds[stage]) : (j += 1) {
            uu = hmac256(pw, &uu);
            for (0..32) |k| t[k] ^= uu[k];
        }
        switch (stage) {
            0 => res.key = t,
            1 => res.hash_key = t,
            else => {
                res.check = [_]u8{0} ** 8;
                for (0..32) |k| res.check[k % 8] ^= t[k];
            },
        }
    }
    return res;
}

/// RAR 5 "tweaked" CRC32: HMAC-SHA256 of the CRC keyed with the hash key, folded to 32 bits
pub fn rar5TweakCrc(hash_key: [32]u8, crc: u32) u32 {
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u32, &raw, crc, .little);
    const d = hmac256(&hash_key, &raw);
    var r: u32 = 0;
    for (0..32) |i| r ^= @as(u32, d[i]) << @intCast((i & 3) * 8);
    return r;
}

/// RAR 2.9 - 4.x key derivation: 0x40000 SHA-1 rounds over UTF-16LE password + salt
pub fn rar4Kdf(pw_utf8: []const u8, salt: [8]u8) struct { key: [16]u8, iv: [16]u8 } {
    var raw = u.Vec(u8).init(u.alloc);
    defer u.alloc.free(raw.items.ptr[0..raw.cap]);
    var view = std.unicode.Utf8View.init(pw_utf8) catch std.unicode.Utf8View.initUnchecked(pw_utf8);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            const hi: u16 = @intCast(0xd800 + (v >> 10));
            const lo: u16 = @intCast(0xdc00 + (v & 0x3ff));
            raw.push(@truncate(hi));
            raw.push(@truncate(hi >> 8));
            raw.push(@truncate(lo));
            raw.push(@truncate(lo >> 8));
        } else {
            raw.push(@truncate(cp));
            raw.push(@truncate(cp >> 8));
        }
    }
    raw.pushSlice(&salt);
    var h = std.crypto.hash.Sha1.init(.{});
    var iv: [16]u8 = undefined;
    const rounds: u32 = 0x40000;
    var i: u32 = 0;
    while (i < rounds) : (i += 1) {
        h.update(raw.items);
        const num = [3]u8{ @truncate(i), @truncate(i >> 8), @truncate(i >> 16) };
        h.update(&num);
        if (i % (rounds / 16) == 0) {
            var tmp = h;
            var d: [20]u8 = undefined;
            tmp.final(&d);
            iv[i / (rounds / 16)] = d[19];
        }
    }
    var d: [20]u8 = undefined;
    h.final(&d);
    var key: [16]u8 = undefined;
    for (0..4) |w| for (0..4) |b| {
        key[w * 4 + b] = d[w * 4 + (3 - b)];
    };
    return .{ .key = key, .iv = iv };
}
