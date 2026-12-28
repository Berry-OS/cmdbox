// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0
// curl: HTTP/HTTPS/FTP/file transfers (methods, redirects, auth, proxy, cookies, multipart,
// compression, skip_to, progress meter).
const std = @import("std");
const u = @import("util.zig");
const bulk = @import("bulk.zig");
const flate = @import("inflate.zig");
const linux = std.os.linux;
const wget = @import("wget.zig");
const Url = wget.Url;
const Connection = @import("http_connection.zig").Connection;
const Reader = std.Io.Reader;
const List = std.ArrayList(u8);

const Opts = struct {
    silent: bool = false,
    show_error: bool = false,
    fail: bool = false,
    fail_body: bool = false,
    follow: bool = false,
    head: bool = false,
    include: bool = false,
    verbose: bool = false,
    remote_name: bool = false,
    remote_time: bool = false,
    insecure: bool = false,
    get: bool = false,
    compressed: bool = false,
    progress: bool = false,
    no_meter: bool = false,
    list_only: bool = false,
    json: bool = false,
    output: ?[]const u8 = null,
    dump: ?[]const u8 = null,
    ca_file: ?[]const u8 = null,
    method: ?[]const u8 = null,
    user_agent: []const u8 = "curl/8.0.0-cmdbox",
    referer: ?[]const u8 = null,
    user: ?[]const u8 = null,
    proxy: ?[]const u8 = null,
    no_proxy: ?[]const u8 = null,
    range: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    cookie_jar: ?[]const u8 = null,
    write_out: ?[]const u8 = null,
    upload: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    time_cond: ?[]const u8 = null,
    time_unmodified: bool = false,
    resume_at: ?u64 = null,
    resume_auto: bool = false,
    connect_timeout: c_int = 300000,
    max_time: c_int = -1,
    max_redirs: usize = 50,
    retry: usize = 0,
    headers: []const []const u8 = &.{},
};

const same = u.same;
fn fail(code: u8, comptime fmt: []const u8, args: anytype, o: Opts) u8 {
    if (!o.silent or o.show_error) u.errf("curl: ({d}) " ++ fmt ++ "\n", .{code} ++ args);
    return code;
}
fn seconds(text: []const u8) !c_int {
    const v = try std.fmt.parseFloat(f64, text);
    if (!std.math.isFinite(v) or v < 0) return error.Invalid;
    if (v == 0) return -1;
    return @intFromFloat(@min(@max(@ceil(v * 1000), 1), 2147483647));
}
fn hasHeader(o: Opts, name: []const u8) bool {
    for (o.headers) |h| {
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse h.len;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, h[0..colon], " \t"), name)) return true;
    }
    return false;
}

// ---------- output sink with progress meter ----------
const Out = struct {
    file: u.File,
    list: ?*List = null,
    fn write(self: Out, data: []const u8) bool {
        if (self.list) |l| {
            l.appendSlice(u.alloc, data) catch return false;
            return true;
        }
        return self.file.write(data);
    }
};
var g_meter = false;
var g_total: u64 = 0;
var g_base: u64 = 0;
var g_done: u64 = 0;
var g_start: i64 = 0;
var g_last: i64 = 0;
fn human(n: u64, buf: []u8) []const u8 {
    const units = "kMGT";
    var v: f64 = @floatFromInt(n);
    if (n < 1024) return u.bufPrint(buf, "{d}", .{n}) catch "";
    var idx: usize = 0;
    v /= 1024;
    while (v >= 1024 and idx + 1 < units.len) : (idx += 1) v /= 1024;
    return u.bufPrint(buf, "{d:.1}{c}", .{ v, units[idx] }) catch "";
}
fn tick(force: bool) void {
    if (!g_meter) return;
    const now = u.nowMonoNanos();
    if (!force and now - g_last < 200_000_000) return;
    g_last = now;
    const total = g_base + g_done;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    const elapsed = @max(@as(f64, @floatFromInt(now - g_start)) / 1e9, 0.001);
    const rate: u64 = @intFromFloat(@as(f64, @floatFromInt(g_done)) / elapsed);
    if (g_total > 0) u.errf("\r{d:>3}% {s:>7} of {s:>7} {s:>7}/s", .{ @min(100, total * 100 / g_total), human(total, &b1), human(g_total, &b2), human(rate, &b3) }) else u.errf("\r{s:>7} received {s:>7}/s", .{ human(total, &b1), human(rate, &b3) });
}
fn tickStart(total: ?u64, base: u64, enabled: bool) void {
    g_meter = enabled;
    g_total = if (total) |t| t + base else 0;
    g_base = base;
    g_done = 0;
    g_start = u.nowMonoNanos();
    g_last = 0;
}
fn tickEnd() void {
    if (g_meter) {
        tick(true);
        u.errf("\n", .{});
        g_meter = false;
    }
}

// ---------- dates ----------
fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}
const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const wdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
fn parseHttpDate(text: []const u8) ?i64 {
    var it = std.mem.tokenizeAny(u8, text, " ,:-");
    var tok: [8][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |t| {
        if (n == tok.len) break;
        tok[n] = t;
        n += 1;
    }
    if (n < 7) return null;
    const d = std.fmt.parseInt(i64, tok[1], 10) catch return null;
    var mon: i64 = 0;
    for (months, 0..) |mn, k| if (std.ascii.eqlIgnoreCase(mn, tok[2])) {
        mon = @intCast(k + 1);
    };
    if (mon == 0) return null;
    var y = std.fmt.parseInt(i64, tok[3], 10) catch return null;
    if (y < 100) y += if (y < 70) 2000 else 1900;
    const hh = std.fmt.parseInt(i64, tok[4], 10) catch return null;
    const mm = std.fmt.parseInt(i64, tok[5], 10) catch return null;
    const ss = std.fmt.parseInt(i64, tok[6], 10) catch return null;
    return daysFromCivil(y, mon, d) * 86400 + hh * 3600 + mm * 60 + ss;
}
fn fmtHttpDate(t: i64) []const u8 {
    const days = @divFloor(t, 86400);
    const rem = @mod(t, 86400);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + (if (m <= 2) @as(i64, 1) else 0);
    return u.allocPrint(u.alloc, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ wdays[@intCast(@mod(days, 7))], d, months[@intCast(m - 1)], y, @divFloor(rem, 3600), @divFloor(@mod(rem, 3600), 60), @mod(rem, 60) }) catch "";
}

// ---------- cookies ----------
const Cookie = struct { domain: []const u8, sub: bool, path: []const u8, secure: bool, name: []const u8, value: []const u8 };
var jar = std.ArrayList(Cookie).empty;
var jar_on = false;
fn jarPut(c: Cookie) void {
    for (jar.items, 0..) |e, k| if (same(e.name, c.name) and same(e.domain, c.domain) and same(e.path, c.path)) {
        jar.items[k] = c;
        return;
    };
    jar.append(u.alloc, c) catch {};
}
fn jarRemove(c: Cookie) void {
    for (jar.items, 0..) |e, k| if (same(e.name, c.name) and same(e.domain, c.domain) and same(e.path, c.path)) {
        _ = jar.orderedRemove(k);
        return;
    };
}
fn jarLoad(path: []const u8) void {
    const data = @import("input.zig").read(path, true) orelse return;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        var l = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, l, "#HttpOnly_")) l = l[10..] else if (l.len == 0 or l[0] == '#') continue;
        var f = std.mem.splitScalar(u8, l, '\t');
        const dom = f.next() orelse continue;
        const sub = f.next() orelse continue;
        const p = f.next() orelse continue;
        const sec = f.next() orelse continue;
        _ = f.next() orelse continue;
        const name = f.next() orelse continue;
        const value = f.next() orelse "";
        jarPut(.{ .domain = std.mem.trimStart(u8, dom, "."), .sub = std.ascii.eqlIgnoreCase(sub, "TRUE"), .path = p, .secure = std.ascii.eqlIgnoreCase(sec, "TRUE"), .name = name, .value = value });
    }
}
fn jarSave(path: []const u8) bool {
    var out = List.empty;
    out.appendSlice(u.alloc, "# Netscape HTTP Cookie File\n") catch return false;
    for (jar.items) |c| out.print(u.alloc, "{s}{s}\t{s}\t{s}\t{s}\t0\t{s}\t{s}\n", .{ if (c.sub) "." else "", c.domain, if (c.sub) "TRUE" else "FALSE", c.path, if (c.secure) "TRUE" else "FALSE", c.name, c.value }) catch return false;
    if (same(path, "-")) {
        u.out(out.items);
        return true;
    }
    const f = u.File.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600) orelse return false;
    defer f.close();
    return f.write(out.items);
}
fn jarSet(url: Url, header: []const u8) void {
    var parts = std.mem.splitScalar(u8, header, ';');
    const first = std.mem.trim(u8, parts.next() orelse return, " \t");
    const eq = std.mem.indexOfScalar(u8, first, '=') orelse return;
    var c = Cookie{ .domain = url.host, .sub = false, .path = "/", .secure = false, .name = u.alloc.dupe(u8, first[0..eq]) catch return, .value = u.alloc.dupe(u8, first[eq + 1 ..]) catch return };
    const q = std.mem.indexOfScalar(u8, url.path, '?') orelse url.path.len;
    const dir = u.dirname(url.path[0..q]);
    c.path = if (dir.len == 0) "/" else u.alloc.dupe(u8, dir) catch return;
    var delete = false;
    while (parts.next()) |raw| {
        const a = std.mem.trim(u8, raw, " \t");
        const ae = std.mem.indexOfScalar(u8, a, '=');
        const an = a[0 .. ae orelse a.len];
        const av = if (ae) |x| a[x + 1 ..] else "";
        if (std.ascii.eqlIgnoreCase(an, "Domain") and av.len > 0) {
            const d = std.mem.trimStart(u8, av, ".");
            if (std.ascii.eqlIgnoreCase(d, url.host) or url.host.len > d.len and std.ascii.endsWithIgnoreCase(url.host, d) and url.host[url.host.len - d.len - 1] == '.') {
                c.domain = u.alloc.dupe(u8, d) catch return;
                c.sub = true;
            } else return;
        } else if (std.ascii.eqlIgnoreCase(an, "Path") and av.len > 0 and av[0] == '/') c.path = u.alloc.dupe(u8, av) catch return else if (std.ascii.eqlIgnoreCase(an, "Secure")) c.secure = true else if (std.ascii.eqlIgnoreCase(an, "Max-Age")) {
            const n = std.fmt.parseInt(i64, av, 10) catch 1;
            if (n <= 0) delete = true;
        } else if (std.ascii.eqlIgnoreCase(an, "Expires")) {
            if (parseHttpDate(av)) |t| if (t <= u.nowSecs()) {
                delete = true;
            };
        }
    }
    if (delete) jarRemove(c) else jarPut(c);
}
fn jarHeader(url: Url) ?[]const u8 {
    if (!jar_on) return null;
    var out = List.empty;
    const q = std.mem.indexOfScalar(u8, url.path, '?') orelse url.path.len;
    const path = url.path[0..q];
    for (jar.items) |c| {
        const dom_ok = std.ascii.eqlIgnoreCase(c.domain, url.host) or c.sub and url.host.len > c.domain.len and std.ascii.endsWithIgnoreCase(url.host, c.domain) and url.host[url.host.len - c.domain.len - 1] == '.';
        if (!dom_ok or (c.secure and !url.https)) continue;
        const path_ok = std.mem.startsWith(u8, path, c.path) and (c.path.len == 0 or std.mem.endsWith(u8, c.path, "/") or path.len == c.path.len or path[c.path.len] == '/');
        if (!path_ok) continue;
        if (out.items.len > 0) out.appendSlice(u.alloc, "; ") catch return null;
        out.print(u.alloc, "{s}={s}", .{ c.name, c.value }) catch return null;
    }
    return if (out.items.len > 0) out.items else null;
}

// ---------- proxy ----------
fn noProxy(host: []const u8, list: ?[]const u8) bool {
    var it = std.mem.splitScalar(u8, list orelse u.getEnv("no_proxy") orelse u.getEnv("NO_PROXY") orelse "", ',');
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t");
        if (same(t, "*")) return true;
        if (t.len == 0) continue;
        const d = std.mem.trimStart(u8, t, ".");
        if (std.ascii.eqlIgnoreCase(host, d) or host.len > d.len and host[host.len - d.len - 1] == '.' and std.ascii.endsWithIgnoreCase(host, d)) return true;
    }
    return false;
}
fn proxyFor(url: Url, o: Opts) !?Url {
    if (noProxy(url.host, o.no_proxy)) return null;
    const v = o.proxy orelse (if (url.https) u.getEnv("https_proxy") orelse u.getEnv("HTTPS_PROXY") else u.getEnv("http_proxy")) orelse u.getEnv("all_proxy") orelse u.getEnv("ALL_PROXY");
    const text = v orelse return null;
    if (text.len == 0) return null;
    const full = if (std.mem.indexOf(u8, text, "://") == null) try u.allocPrint(u.alloc, "http://{s}", .{text}) else text;
    const p = try Url.parse(full);
    if (p.https) return error.UnsupportedProxy;
    return p;
}

// ---------- HTTP ----------
const Head = struct { status: u16, raw: []const u8, length: ?u64 = null, chunked: bool = false, location: ?[]const u8 = null, encoding: ?[]const u8 = null, modified: ?[]const u8 = null, cookies: []const []const u8 = &.{} };
fn readHead(reader: *Reader) !Head {
    while (true) {
        var raw = List.empty;
        var cookies = std.ArrayList([]const u8).empty;
        const first = try wget.line(reader);
        if (!std.mem.startsWith(u8, first, "HTTP/")) return error.BadResponse;
        const sp = std.mem.indexOfScalar(u8, first, ' ') orelse return error.BadResponse;
        if (sp + 4 > first.len) return error.BadResponse;
        var h = Head{ .status = try std.fmt.parseInt(u16, first[sp + 1 .. sp + 4], 10), .raw = "" };
        try raw.appendSlice(u.alloc, first);
        try raw.appendSlice(u.alloc, "\r\n");
        while (true) {
            const t = try wget.line(reader);
            try raw.appendSlice(u.alloc, t);
            try raw.appendSlice(u.alloc, "\r\n");
            if (raw.items.len > 1048576) return error.BadResponse;
            if (t.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, t, ':') orelse continue;
            const name = t[0..colon];
            const value = std.mem.trim(u8, t[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) h.length = std.fmt.parseInt(u64, value, 10) catch null else if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
                if (std.ascii.indexOfIgnoreCase(value, "chunked") != null) h.chunked = true;
            } else if (std.ascii.eqlIgnoreCase(name, "Location")) h.location = try u.alloc.dupe(u8, value) else if (std.ascii.eqlIgnoreCase(name, "Content-Encoding")) h.encoding = try u.alloc.dupe(u8, value) else if (std.ascii.eqlIgnoreCase(name, "Last-Modified")) h.modified = try u.alloc.dupe(u8, value) else if (std.ascii.eqlIgnoreCase(name, "Set-Cookie")) try cookies.append(u.alloc, try u.alloc.dupe(u8, value));
        }
        h.raw = raw.items;
        h.cookies = cookies.items;
        if (h.status >= 100 and h.status < 200 and h.status != 101) continue;
        return h;
    }
}

var upload_body: bulk.Text = .{}; // what is sent if there is a body

fn request(conn: *Connection, url: Url, proxy: ?Url, o: Opts, method: []const u8, send_auth: bool, body: bool, range: ?[]const u8) !void {
    var b = List.empty;
    const path = if (proxy != null and !url.https) try u.allocPrint(u.alloc, "http://{s}{s}", .{ url.authority, url.path }) else url.path;
    try b.print(u.alloc, "{s} {s} HTTP/1.1\r\nHost: {s}\r\n", .{ method, path, url.authority });
    if (!hasHeader(o, "User-Agent")) try b.print(u.alloc, "User-Agent: {s}\r\n", .{o.user_agent});
    if (!hasHeader(o, "Accept")) try b.appendSlice(u.alloc, if (o.json) "Accept: application/json\r\n" else "Accept: */*\r\n");
    try b.appendSlice(u.alloc, if (o.compressed) "Accept-Encoding: gzip, deflate\r\nConnection: close\r\n" else "Accept-Encoding: identity\r\nConnection: close\r\n");
    if (o.referer) |v| try b.print(u.alloc, "Referer: {s}\r\n", .{v});
    if (range) |v| try b.print(u.alloc, "Range: bytes={s}\r\n", .{v});
    if (o.time_cond) |v| try b.print(u.alloc, "{s}: {s}\r\n", .{ if (o.time_unmodified) "If-Unmodified-Since" else "If-Modified-Since", v });
    var cookie = List.empty;
    if (o.cookie) |v| try cookie.appendSlice(u.alloc, v);
    if (jarHeader(url)) |v| {
        if (cookie.items.len > 0) try cookie.appendSlice(u.alloc, "; ");
        try cookie.appendSlice(u.alloc, v);
    }
    if (cookie.items.len > 0) try b.print(u.alloc, "Cookie: {s}\r\n", .{cookie.items});
    if (send_auth and !hasHeader(o, "Authorization")) {
        if (o.user) |cred| {
            const colon = std.mem.indexOfScalar(u8, cred, ':') orelse cred.len;
            try b.print(u.alloc, "Authorization: Basic {s}\r\n", .{try wget.auth(cred[0..colon], if (colon < cred.len) cred[colon + 1 ..] else "")});
        } else if (url.user) |user| try b.print(u.alloc, "Authorization: Basic {s}\r\n", .{try wget.auth(user, url.password orelse "")});
    }
    if (proxy) |p| if (!url.https) if (p.user) |user| try b.print(u.alloc, "Proxy-Authorization: Basic {s}\r\n", .{try wget.auth(user, p.password orelse "")});
    for (o.headers) |h| {
        if (std.mem.endsWith(u8, h, ":")) continue;
        try b.print(u.alloc, "{s}\r\n", .{h});
    }
    if (body) {
        if (!hasHeader(o, "Content-Type")) try b.print(u.alloc, "Content-Type: {s}\r\n", .{o.content_type orelse if (o.json) "application/json" else "application/x-www-form-urlencoded"});
        try b.print(u.alloc, "Content-Length: {d}\r\n\r\n", .{upload_body.size});
    } else if (!same(method, "GET") and !same(method, "HEAD")) try b.appendSlice(u.alloc, "Content-Length: 0\r\n\r\n") else try b.appendSlice(u.alloc, "\r\n");
    if (o.verbose) verbose(">", b.items);
    try conn.writer.writeAll(b.items);
    if (body) try upload_body.send(conn.writer, 0);
    try conn.writer.flush();
    try conn.output.writer.flush();
}

fn verbose(prefix: []const u8, text: []const u8) void {
    var it = std.mem.splitSequence(u8, text, "\r\n");
    while (it.next()) |l| if (l.len > 0) u.errf("{s} {s}\n", .{ prefix, l });
}

fn expand(fmt: []const u8, r: Result, url: []const u8) void {
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        const ch = fmt[i];
        if (ch == '\\' and i + 1 < fmt.len) {
            i += 1;
            switch (fmt[i]) {
                'n' => u.out("\n"),
                't' => u.out("\t"),
                'r' => u.out("\r"),
                '\\' => u.out("\\"),
                else => u.outf("\\{c}", .{fmt[i]}),
            }
        } else if (ch == '%' and i + 1 < fmt.len and fmt[i + 1] == '{') {
            const end = std.mem.indexOfScalarPos(u8, fmt, i, '}') orelse {
                u.out(fmt[i..]);
                return;
            };
            const name = fmt[i + 2 .. end];
            if (same(name, "http_code") or same(name, "response_code")) u.outf("{d:0>3}", .{r.status}) else if (same(name, "size_download")) u.outf("{d}", .{r.size}) else if (same(name, "url_effective")) u.out(url) else if (same(name, "exitcode")) u.outf("{d}", .{r.code}) else if (same(name, "num_redirects")) u.outf("{d}", .{r.redirects}) else if (same(name, "content_type")) u.out(r.content_type) else if (same(name, "time_total")) u.outf("{d:.6}", .{r.seconds});
            i = end;
        } else if (ch == '%' and i + 1 < fmt.len and fmt[i + 1] == '%') {
            u.out("%");
            i += 1;
        } else u.outf("{c}", .{ch});
    }
}

const Result = struct { code: u8, status: u16 = 0, size: u64 = 0, url: []const u8 = "", redirects: usize = 0, content_type: []const u8 = "", seconds: f64 = 0 };

fn inflate(data: []const u8, enc: []const u8) ?[]const u8 {
    const Container = enum { gzip, zlib, raw };
    const containers: []const Container = if (std.ascii.indexOfIgnoreCase(enc, "gzip") != null) &.{.gzip} else &.{ .zlib, .raw };
    const engine = u.alloc.create(flate.Inflate) catch return null;
    defer u.alloc.destroy(engine);
    for (containers) |container| {
        var r = Reader.fixed(data);
        var out = u.Vec(u8).init(u.alloc);
        const good = blk: {
            switch (container) {
                .gzip => flate.skipGzipHeader(&r) catch break :blk false,
                .zlib => {
                    const h = r.takeInt(u16, .big) catch break :blk false;
                    // deflate, valid header check, no preset dictionary
                    if (h & 0x0f00 != 0x0800 or h % 31 != 0 or h & 0x20 != 0) break :blk false;
                },
                .raw => {},
            }
            engine.init(&r);
            while (engine.next() catch break :blk false) |bytes| out.pushSlice(bytes);
            const trailer: usize = switch (container) {
                .gzip => 8,
                .zlib => 4,
                .raw => 0,
            };
            r.discardAll(trailer) catch break :blk false;
            break :blk true;
        };
        if (good) return out.items;
        out.deinit();
    }
    return null;
}

const Sink = struct { out: Out, opened: bool };
fn openOut(name: ?[]const u8, append: bool) ?Sink {
    if (name) |n| if (!same(n, "-")) {
        const f = u.File.open(n, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = append, .TRUNC = !append }, 0o666) orelse return null;
        return .{ .out = .{ .file = f }, .opened = true };
    };
    return .{ .out = .{ .file = .{ .fd = 1 } }, .opened = false };
}
fn meterOn(o: Opts, out_name: ?[]const u8) bool {
    if (o.no_meter or (o.silent and !o.progress)) return false;
    if (o.silent) return false;
    return o.progress or (out_name != null and !same(out_name.?, "-"));
}

fn transfer(original: []const u8, o: Opts, out_name: ?[]const u8, body_data: bool, dump: ?u.File) Result {
    const t0 = u.nowMonoNanos();
    var r = transferInner(original, o, out_name, body_data, dump);
    r.seconds = @as(f64, @floatFromInt(u.nowMonoNanos() - t0)) / 1e9;
    return r;
}
fn transferInner(original: []const u8, o: Opts, out_name: ?[]const u8, body_data: bool, dump: ?u.File) Result {
    if (std.ascii.startsWithIgnoreCase(original, "file://")) return fileTransfer(original[7..], o, out_name);
    if (std.ascii.startsWithIgnoreCase(original, "ftp://")) return ftpTransfer(original[6..], o, out_name);
    var url = Url.parse(original) catch |err| return .{ .code = if (err == error.UnsupportedScheme) fail(1, "Protocol not supported or disabled in libcurl", .{}, o) else fail(3, "URL rejected: Malformed input to a URL function", .{}, o) };
    const initial = url;
    var method: []const u8 = o.method orelse if (o.head) "HEAD" else if (body_data or o.upload != null) (if (o.upload != null) "PUT" else "POST") else "GET";
    var body = body_data;
    var redirects: usize = 0;
    var skip_to: u64 = 0;
    if (o.resume_auto) {
        if (out_name) |n| if (!same(n, "-")) if (u.stat(n, true)) |st| {
            skip_to = st.size;
        };
    } else if (o.resume_at) |v| skip_to = v;
    while (true) {
        const proxy = proxyFor(url, o) catch return .{ .code = fail(5, "Could not resolve proxy", .{}, o) };
        const remote = proxy orelse url;
        const conn = Connection.open(remote.host, remote.port, o.connect_timeout, o.max_time) catch |err| return .{ .code = if (err == error.DnsFailure) fail(6, "Could not resolve host: {s}", .{remote.host}, o) else fail(7, "Failed to connect to {s} port {d}", .{ remote.host, remote.port }, o) };
        defer conn.close();
        if (proxy != null and url.https) {
            const v6 = std.mem.indexOfScalar(u8, url.host, ':') != null;
            const target = u.allocPrint(u.alloc, "{s}{s}{s}:{d}", .{ if (v6) "[" else "", url.host, if (v6) "]" else "", url.port }) catch return .{ .code = 27 };
            conn.writer.print("CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ target, target }) catch return .{ .code = fail(7, "proxy connect failed", .{}, o) };
            if (proxy.?.user) |user| conn.writer.print("Proxy-Authorization: Basic {s}\r\n", .{wget.auth(user, proxy.?.password orelse "") catch return .{ .code = 27 }}) catch return .{ .code = 56 };
            conn.writer.writeAll("\r\n") catch return .{ .code = 56 };
            conn.writer.flush() catch return .{ .code = 56 };
            conn.output.writer.flush() catch return .{ .code = 56 };
            const reply = readHead(conn.reader) catch return .{ .code = fail(56, "Failure when receiving data from the peer", .{}, o) };
            if (reply.status != 200) return .{ .code = fail(56, "CONNECT tunnel failed, response {d}", .{reply.status}, o) };
        }
        if (url.https) conn.startTls(url.host, o.ca_file, !o.insecure) catch |err| {
            const n = @errorName(err);
            const cert = std.mem.indexOf(u8, n, "Certificate") != null or std.mem.indexOf(u8, n, "Host") != null or std.mem.indexOf(u8, n, "Trusted") != null or std.mem.indexOf(u8, n, "CaFile") != null;
            return .{ .code = if (cert) fail(60, "SSL certificate problem: {s}", .{n}, o) else fail(35, "TLS connect error: {s}", .{n}, o) };
        };
        const same_host = std.ascii.eqlIgnoreCase(initial.host, url.host) and initial.port == url.port and initial.https == url.https;
        if (o.verbose) u.errf("* Connected to {s} port {d}\n", .{ url.host, url.port });
        const range: ?[]const u8 = if (skip_to > 0) u.allocPrint(u.alloc, "{d}-", .{skip_to}) catch null else o.range;
        request(conn, url, proxy, o, method, same_host, body, range) catch return .{ .code = fail(55, "Failed sending data to the peer", .{}, o) };
        const head = readHead(conn.reader) catch return .{ .code = fail(if (o.max_time > 0) 28 else 52, "Empty reply from server or bad response", .{}, o) };
        if (o.verbose) verbose("<", head.raw);
        if (jar_on) for (head.cookies) |ck| jarSet(url, ck);
        const eff = u.allocPrint(u.alloc, "{s}://{s}{s}", .{ if (url.https) "https" else "http", url.authority, url.path }) catch "";
        const is_redirect = head.status == 301 or head.status == 302 or head.status == 303 or head.status == 307 or head.status == 308;
        if (o.follow and is_redirect and head.location != null) {
            if (redirects >= o.max_redirs) return .{ .code = fail(47, "Maximum ({d}) redirects followed", .{o.max_redirs}, o), .status = head.status };
            const next = url.resolve(head.location.?) catch return .{ .code = fail(3, "Malformed redirect URL", .{}, o) };
            url = Url.parse(next) catch return .{ .code = fail(3, "Malformed redirect URL", .{}, o) };
            redirects += 1;
            if (o.verbose) u.errf("* Issue another request to this URL: '{s}'\n", .{next});
            if ((head.status == 303 and !same(method, "HEAD")) or ((head.status == 301 or head.status == 302) and same(method, "POST") and o.method == null)) {
                method = "GET";
                body = false;
            }
            continue;
        }
        if (dump) |d| _ = d.write(head.raw);
        const ctype = ctypeOf(head.raw);
        var res = Result{ .code = 0, .status = head.status, .url = eff, .redirects = redirects, .content_type = ctype };
        const failed = o.fail and head.status >= 400;
        if (failed and !o.fail_body) {
            res.code = fail(22, "The requested URL returned error: {d}", .{head.status}, o);
            return res;
        }
        if (skip_to > 0 and head.status == 416) return res;
        const append = skip_to > 0 and head.status == 206;
        if (!append) skip_to = 0;
        const no_body = same(method, "HEAD") or head.status == 204 or head.status == 304;
        var sink = Sink{ .out = .{ .file = .{ .fd = 1 } }, .opened = false };
        if (!no_body or o.include) {
            sink = openOut(out_name, append) orelse {
                res.code = fail(23, "Failure writing output to destination: {s}", .{out_name.?}, o);
                return res;
            };
        }
        defer if (sink.opened) sink.out.file.close();
        if (o.include and !sink.out.write(head.raw)) {
            res.code = 23;
            return res;
        }
        if (!no_body) {
            var buffered = List.empty;
            const decode = o.compressed and head.encoding != null and (std.ascii.indexOfIgnoreCase(head.encoding.?, "gzip") != null or std.ascii.indexOfIgnoreCase(head.encoding.?, "deflate") != null);
            const target = if (decode) Out{ .file = sink.out.file, .list = &buffered } else sink.out;
            tickStart(if (decode) null else head.length, skip_to, meterOn(o, out_name) and !failed);
            const count = readBody(conn.reader, target, head.chunked, head.length) catch |err| {
                tickEnd();
                res.code = if (err == error.FileFailure) fail(23, "Failure writing output to destination", .{}, o) else fail(56, "Failure when receiving data from the peer", .{}, o);
                return res;
            };
            tickEnd();
            res.size = count;
            if (decode) {
                const plain = inflate(buffered.items, head.encoding.?) orelse {
                    res.code = fail(61, "Unrecognized content encoding type", .{}, o);
                    return res;
                };
                if (!sink.out.write(plain)) {
                    res.code = fail(23, "Failure writing output to destination", .{}, o);
                    return res;
                }
                res.size = plain.len;
            }
        }
        if (o.remote_time and sink.opened) if (head.modified) |m| if (parseHttpDate(m)) |t| setMtime(out_name.?, t);
        if (failed) res.code = fail(22, "The requested URL returned error: {d}", .{head.status}, o);
        return res;
    }
}
fn ctypeOf(raw: []const u8) []const u8 {
    var it = std.mem.splitSequence(u8, raw, "\r\n");
    while (it.next()) |l| if (std.ascii.startsWithIgnoreCase(l, "content-type:")) return std.mem.trim(u8, l[13..], " \t");
    return "";
}
fn setMtime(path: []const u8, t: i64) void {
    const ts = [2]linux.timespec{ .{ .sec = @intCast(t), .nsec = 0 }, .{ .sec = @intCast(t), .nsec = 0 } };
    _ = linux.utimensat(linux.AT.FDCWD, u.zstr(path), &ts, 0);
}

fn readBody(reader: *Reader, out: Out, chunked: bool, length: ?u64) !u64 {
    var total: u64 = 0;
    if (chunked) {
        while (true) {
            const header = wget.line(reader) catch return error.NetworkFailure;
            const end = std.mem.indexOfScalar(u8, header, ';') orelse header.len;
            const size = std.fmt.parseInt(u64, std.mem.trim(u8, header[0..end], " \t"), 16) catch return error.NetworkFailure;
            if (size == 0) {
                while (true) if ((wget.line(reader) catch break).len == 0) break;
                return total;
            }
            total += try copy(reader, out, size);
            _ = reader.take(2) catch return error.NetworkFailure;
        }
    }
    return try copy(reader, out, length);
}
fn copy(reader: *Reader, out: Out, count: ?u64) !u64 {
    var remaining = count;
    var total: u64 = 0;
    var buf: [16384]u8 = undefined;
    while (remaining == null or remaining.? > 0) {
        const want = if (remaining) |n| @min(n, buf.len) else buf.len;
        const got = reader.readSliceShort(buf[0..@intCast(want)]) catch return error.NetworkFailure;
        if (got == 0) {
            if (remaining != null and remaining.? > 0) return error.NetworkFailure;
            break;
        }
        if (!out.write(buf[0..got])) return error.FileFailure;
        total += got;
        g_done += got;
        tick(false);
        if (remaining) |*n| n.* -= got;
    }
    return total;
}

// ---------- file:// ----------
fn fileTransfer(rest: []const u8, o: Opts, out_name: ?[]const u8) Result {
    var path = rest;
    if (std.ascii.startsWithIgnoreCase(path, "localhost/")) path = path[9..];
    if (path.len == 0 or path[0] != '/') return .{ .code = fail(3, "URL rejected: Bad file:// URL", .{}, o) };
    const decoded = wget.percent(path) catch path;
    const file = u.File.open(decoded, .{ .ACCMODE = .RDONLY }, 0);
    if (file == null or u.isDir(decoded)) return .{ .code = fail(37, "Couldn't open file {s}", .{decoded}, o) };
    var data = bulk.Text.open(file.?.fd, 1 << 20);
    defer data.deinit();
    defer file.?.close();
    var start: u64 = 0;
    var end = data.size;
    if (o.resume_at) |v| start = @min(v, data.size);
    const sink = openOut(out_name, false) orelse return .{ .code = fail(23, "Failure writing output to destination", .{}, o) };
    defer if (sink.opened) sink.out.file.close();
    if (o.range) |rg| {
        const dash = std.mem.indexOfScalar(u8, rg, '-') orelse rg.len;
        start = @min(std.fmt.parseInt(u64, rg[0..dash], 10) catch 0, data.size);
        if (dash + 1 < rg.len) end = @min(data.size, (std.fmt.parseInt(u64, rg[dash + 1 ..], 10) catch data.size) +| 1);
    }
    if (start > end) start = end;
    var at = start;
    while (at < end) {
        const d = data.get(at, 1);
        const part = d[0..@intCast(@min(d.len, end - at))];
        at += part.len;
        if (!sink.out.write(part)) return .{ .code = fail(23, "Failure writing output to destination", .{}, o) };
    }
    return .{ .code = 0, .size = end - start, .url = rest };
}

// ---------- FTP ----------
const Reply = struct { code: u16, text: []const u8 };
fn ftpRead(reader: *Reader) !Reply {
    var first: ?[]const u8 = null;
    while (true) {
        const l = try wget.line(reader);
        if (l.len < 4 and l.len != 3) continue;
        const code = std.fmt.parseInt(u16, l[0..3], 10) catch continue;
        if (first == null) first = l;
        if (l.len == 3 or l[3] == ' ') {
            if (std.fmt.parseInt(u16, first.?[0..3], 10) catch 0 == code) return .{ .code = code, .text = try u.alloc.dupe(u8, l) };
        }
    }
}
fn ftpCmd(conn: *Connection, o: Opts, comptime fmt: []const u8, args: anytype) !Reply {
    var b = List.empty;
    try b.print(u.alloc, fmt ++ "\r\n", args);
    if (o.verbose) u.errf("> {s}", .{b.items});
    try conn.writer.writeAll(b.items);
    try conn.writer.flush();
    try conn.output.writer.flush();
    const r = try ftpRead(conn.reader);
    if (o.verbose) u.errf("< {s}\n", .{r.text});
    return r;
}
fn ftpTransfer(rest: []const u8, o: Opts, out_name: ?[]const u8) Result {
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    var authority = rest[0..slash];
    var path = if (slash < rest.len) rest[slash + 1 ..] else "";
    if (std.mem.indexOfScalar(u8, path, '#')) |h| path = path[0..h];
    var user: []const u8 = "anonymous";
    var pass: []const u8 = "ftp@example.com";
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        const info = authority[0..at];
        const colon = std.mem.indexOfScalar(u8, info, ':');
        user = wget.percent(info[0 .. colon orelse info.len]) catch return .{ .code = 3 };
        pass = if (colon) |c| wget.percent(info[c + 1 ..]) catch return .{ .code = 3 } else "";
        authority = authority[at + 1 ..];
    }
    if (o.user) |cred| {
        const colon = std.mem.indexOfScalar(u8, cred, ':') orelse cred.len;
        user = cred[0..colon];
        pass = if (colon < cred.len) cred[colon + 1 ..] else "";
    }
    var host = authority;
    var port: u16 = 21;
    if (host.len > 0 and host[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return .{ .code = fail(3, "URL rejected", .{}, o) };
        if (close + 2 < host.len and host[close + 1] == ':') port = std.fmt.parseInt(u16, host[close + 2 ..], 10) catch return .{ .code = 3 };
        host = host[1..close];
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |c| {
        port = std.fmt.parseInt(u16, host[c + 1 ..], 10) catch return .{ .code = fail(3, "URL rejected: Port number was not a decimal number", .{}, o) };
        host = host[0..c];
    }
    if (host.len == 0) return .{ .code = fail(3, "URL rejected: No host part in the URL", .{}, o) };
    path = wget.percent(path) catch path;
    for (path) |ch| if (ch == '\r' or ch == '\n') return .{ .code = fail(3, "URL rejected", .{}, o) };
    const conn = Connection.open(host, port, o.connect_timeout, o.max_time) catch |err| return .{ .code = if (err == error.DnsFailure) fail(6, "Could not resolve host: {s}", .{host}, o) else fail(7, "Failed to connect to {s} port {d}", .{ host, port }, o) };
    defer conn.close();
    return ftpSession(conn, host, user, pass, path, o, out_name) catch |err| .{ .code = switch (err) {
        error.Login => fail(67, "Access denied: Login denied", .{}, o),
        error.NotFound => fail(78, "Remote file not found", .{}, o),
        error.WriteFailed => fail(23, "Failure writing output to destination", .{}, o),
        error.Upload => fail(25, "Upload failed", .{}, o),
        error.Data => fail(13, "Weird PASV reply", .{}, o),
        else => fail(56, "FTP control connection failure", .{}, o),
    } };
}
fn ftpSession(conn: *Connection, host: []const u8, user: []const u8, pass: []const u8, path: []const u8, o: Opts, out_name: ?[]const u8) !Result {
    const hello = try ftpRead(conn.reader);
    if (o.verbose) u.errf("< {s}\n", .{hello.text});
    if (hello.code != 220) return error.Control;
    var r = try ftpCmd(conn, o, "USER {s}", .{user});
    if (r.code == 331) r = try ftpCmd(conn, o, "PASS {s}", .{pass});
    if (r.code != 230 and r.code != 232) return error.Login;
    _ = try ftpCmd(conn, o, "TYPE I", .{});
    const listing = path.len == 0 or path[path.len - 1] == '/';
    const upload = o.upload != null;
    var size: ?u64 = null;
    if (!listing and !upload) {
        const s = try ftpCmd(conn, o, "SIZE {s}", .{path});
        if (s.code == 213) size = std.fmt.parseInt(u64, std.mem.trim(u8, s.text[4..], " "), 10) catch null;
        if (s.code == 550 and o.head) return error.NotFound;
    }
    if (o.head and !listing) {
        const s = if (size) |n| n else 0;
        if (!o.silent or true) u.outf("Content-Length: {d}\n", .{s});
        _ = try ftpCmd(conn, o, "QUIT", .{});
        return .{ .code = 0 };
    }
    // passive data connection
    var data: *Connection = undefined;
    const ep = try ftpCmd(conn, o, "EPSV", .{});
    if (ep.code == 229) {
        const a = std.mem.indexOf(u8, ep.text, "|||") orelse return error.Data;
        const b = std.mem.indexOfScalarPos(u8, ep.text, a + 3, '|') orelse return error.Data;
        const dport = std.fmt.parseInt(u16, ep.text[a + 3 .. b], 10) catch return error.Data;
        data = Connection.open(host, dport, o.connect_timeout, o.max_time) catch return error.Data;
    } else {
        const pv = try ftpCmd(conn, o, "PASV", .{});
        if (pv.code != 227) return error.Data;
        const a = std.mem.indexOfScalar(u8, pv.text, '(') orelse return error.Data;
        const b = std.mem.indexOfScalarPos(u8, pv.text, a, ')') orelse return error.Data;
        var nums: [6]u16 = undefined;
        var it = std.mem.splitScalar(u8, pv.text[a + 1 .. b], ',');
        var k: usize = 0;
        while (it.next()) |t| : (k += 1) {
            if (k == 6) return error.Data;
            nums[k] = std.fmt.parseInt(u16, std.mem.trim(u8, t, " "), 10) catch return error.Data;
        }
        if (k != 6) return error.Data;
        data = Connection.open(host, nums[4] * 256 + nums[5], o.connect_timeout, o.max_time) catch return error.Data;
    }
    var closed = false;
    defer if (!closed) data.close();
    var skip_to: u64 = 0;
    if (o.resume_auto) {
        if (out_name) |n| if (!same(n, "-")) if (u.stat(n, true)) |st| {
            skip_to = st.size;
        };
    } else if (o.resume_at) |v| skip_to = v;
    if (upload) {
        var content = bulk.Text.openNamed(o.upload.?, 1 << 20) orelse return error.Upload;
        defer content.deinit();
        if (skip_to > 0) _ = try ftpCmd(conn, o, "REST {d}", .{skip_to});
        const st = try ftpCmd(conn, o, "STOR {s}", .{path});
        if (st.code != 150 and st.code != 125) return error.Upload;
        content.send(data.writer, skip_to) catch return error.Upload;
        data.writer.flush() catch return error.Upload;
        data.output.writer.flush() catch return error.Upload;
        data.close();
        closed = true;
        const fin = try ftpRead(conn.reader);
        if (fin.code != 226 and fin.code != 250) return error.Upload;
        _ = ftpCmd(conn, o, "QUIT", .{}) catch {};
        return .{ .code = 0, .size = content.size };
    }
    if (skip_to > 0 and !listing) {
        const rr = try ftpCmd(conn, o, "REST {d}", .{skip_to});
        if (rr.code != 350) skip_to = 0;
    }
    const st = if (listing) (if (o.list_only) try ftpCmd(conn, o, "NLST {s}", .{path}) else try ftpCmd(conn, o, "LIST {s}", .{path})) else try ftpCmd(conn, o, "RETR {s}", .{path});
    if (st.code == 550) return error.NotFound;
    if (st.code != 150 and st.code != 125) return error.Control;
    const sink = openOut(out_name, skip_to > 0) orelse return error.WriteFailed;
    defer if (sink.opened) sink.out.file.close();
    tickStart(size, skip_to, meterOn(o, out_name));
    const n = copy(data.reader, sink.out, null) catch {
        tickEnd();
        return error.Control;
    };
    tickEnd();
    data.close();
    closed = true;
    _ = ftpRead(conn.reader) catch {};
    _ = ftpCmd(conn, o, "QUIT", .{}) catch {};
    return .{ .code = 0, .size = n };
}

// ---------- options ----------
fn encodeForm(out: *bulk.Spool, text: []const u8) void {
    const hex = "0123456789ABCDEF";
    for (text) |b| out.add(if (std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "-._~", b) != null) &.{b} else &.{ '%', hex[b >> 4], hex[b & 15] });
}
fn bad(msg: []const u8) u8 {
    u.errf("curl: option {s}: is unknown or missing/invalid argument\ncurl: try 'curl --help' for more information\n", .{msg});
    return 2;
}
fn buildMultipart(out: *bulk.Spool, forms: []const []const u8, boundary: []const u8) bool {
    for (forms) |f| {
        var b = List.empty;
        defer b.deinit(u.alloc);
        const eq = std.mem.indexOfScalar(u8, f, '=') orelse return false;
        const name = f[0..eq];
        var val = f[eq + 1 ..];
        var ctype: ?[]const u8 = null;
        var fname: ?[]const u8 = null;
        var content: []const u8 = val;
        var from: ?[]const u8 = null;
        var is_file = false;
        if (val.len > 0 and (val[0] == '@' or val[0] == '<')) {
            const as_file = val[0] == '@';
            val = val[1..];
            var segs = std.mem.splitScalar(u8, val, ';');
            const p = segs.next().?;
            while (segs.next()) |s| {
                if (std.mem.startsWith(u8, s, "type=")) ctype = s[5..] else if (std.mem.startsWith(u8, s, "filename=")) fname = std.mem.trim(u8, s[9..], "\"");
            }
            from = p;
            if (as_file) {
                is_file = true;
                if (fname == null) fname = u.basename(p);
                if (ctype == null) ctype = "application/octet-stream";
            }
        } else if (std.mem.indexOf(u8, val, ";type=")) |t| {
            ctype = val[t + 6 ..];
            content = val[0..t];
        }
        b.print(u.alloc, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"", .{ boundary, name }) catch return false;
        if (is_file) b.print(u.alloc, "; filename=\"{s}\"", .{fname.?}) catch return false;
        b.appendSlice(u.alloc, "\r\n") catch return false;
        if (ctype) |t| b.print(u.alloc, "Content-Type: {s}\r\n", .{t}) catch return false;
        b.appendSlice(u.alloc, "\r\n") catch return false;
        out.add(b.items);
        if (from) |p| {
            if (!addFile(out, p, .plain)) return false;
        } else out.add(content);
        out.add("\r\n");
    }
    for ([_][]const u8{ "--", boundary, "--\r\n" }) |x| out.add(x);
    return true;
}

/// The contents of a file, without line ends or in the encoding of a form if asked for.
fn addFile(out: *bulk.Spool, name: []const u8, how: enum { plain, joined, encoded }) bool {
    var t = bulk.Text.openNamed(name, 1 << 20) orelse return false;
    defer t.deinit();
    var at: u64 = 0;
    while (at < t.size) {
        const all = t.get(at, 1);
        const part = all[0..@min(all.len, 1 << 16)];
        at += part.len;
        switch (how) {
            .plain => out.add(part),
            .joined => {
                var it = std.mem.tokenizeAny(u8, part, "\r\n");
                while (it.next()) |x| out.add(x);
            },
            .encoded => encodeForm(out, part),
        }
    }
    return true;
}

const long_opts = [_]struct { []const u8, u8 }{
    .{ "--silent", 's' },         .{ "--show-error", 'S' },   .{ "--fail", 'f' },            .{ "--fail-with-body", 'W' },
    .{ "--location", 'L' },       .{ "--head", 'I' },         .{ "--include", 'i' },         .{ "--verbose", 'v' },
    .{ "--remote-name", 'O' },    .{ "--remote-time", 'R' },  .{ "--insecure", 'k' },        .{ "--get", 'G' },
    .{ "--compressed", 'Z' },     .{ "--progress-bar", '#' }, .{ "--list-only", 'l' },       .{ "--output", 'o' },
    .{ "--dump-header", 'D' },    .{ "--request", 'X' },      .{ "--user-agent", 'A' },      .{ "--referer", 'e' },
    .{ "--user", 'u' },           .{ "--proxy", 'x' },        .{ "--range", 'r' },           .{ "--cookie", 'b' },
    .{ "--cookie-jar", 'c' },     .{ "--continue-at", 'C' },  .{ "--form", 'F' },            .{ "--write-out", 'w' },
    .{ "--upload-file", 'T' },    .{ "--data", 'd' },         .{ "--data-ascii", 'd' },      .{ "--data-binary", 'B' },
    .{ "--data-urlencode", 'U' }, .{ "--json", 'J' },         .{ "--header", 'H' },          .{ "--max-time", 'm' },
    .{ "--retry", 'Y' },          .{ "--cacert", 'K' },       .{ "--connect-timeout", 'Q' }, .{ "--max-redirs", 'M' },
    .{ "--noproxy", 'N' },        .{ "--url", 'V' },          .{ "--time-cond", 'z' },       .{ "--no-progress-meter", 'P' },
    .{ "--http2", 'n' },          .{ "--http1.1", 'n' },      .{ "--http1.0", 'n' },         .{ "--globoff", 'n' },
    .{ "--no-keepalive", 'n' },   .{ "--no-buffer", 'n' },    .{ "--ipv4", '4' },            .{ "--ipv6", '6' },
    .{ "--retry-delay", 'p' },    .{ "--proto-default", 'p' }, .{ "--proto", 'p' },          .{ "--tlsv1.2", 'n' },
    .{ "--silent-fail", 'n' },
};
const short_with_arg = "oDXAeuxrbcCFwTdHmz";
const short_plain = "sSfLIivORkG#lZ46";

pub fn run(args: []const []const u8) u8 {
    var o = Opts{};
    var urls = u.Vec([]const u8).init(u.alloc);
    var hdrs = u.Vec([]const u8).init(u.alloc);
    var forms = u.Vec([]const u8).init(u.alloc);
    var data = bulk.Spool{};
    var have_data = false;
    var outputs = u.Vec(?[]const u8).init(u.alloc);
    var st = State{ .o = &o, .urls = &urls, .hdrs = &hdrs, .forms = &forms, .data = &data, .have_data = &have_data, .outputs = &outputs };
    var options = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options and same(arg, "--")) {
            options = false;
            continue;
        }
        if (options and std.mem.startsWith(u8, arg, "--")) {
            const eq = std.mem.indexOfScalar(u8, arg, '=');
            const name = arg[0 .. eq orelse arg.len];
            var code: ?u8 = null;
            for (long_opts) |entry| if (same(entry[0], name)) {
                code = entry[1];
            };
            const c = code orelse return bad(arg);
            var value: ?[]const u8 = if (eq) |e| arg[e + 1 ..] else null;
            if (std.mem.indexOfScalar(u8, short_with_arg ++ "BUJYKQMNVp", c) != null and value == null) {
                i += 1;
                if (i >= args.len) return bad(arg);
                value = args[i];
            }
            st.handle(c, value orelse "") catch return bad(arg);
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            var k: usize = 1;
            while (k < arg.len) : (k += 1) {
                const flag = arg[k];
                if (std.mem.indexOfScalar(u8, short_plain, flag) != null) {
                    st.handle(flag, "") catch return bad(arg);
                } else if (std.mem.indexOfScalar(u8, "N0123 46gjq", flag) != null) {
                    continue;
                } else if (std.mem.indexOfScalar(u8, short_with_arg, flag) != null) {
                    const v = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                        i += 1;
                        if (i == args.len) return bad(arg);
                        break :blk args[i];
                    };
                    st.handle(flag, v) catch return bad(arg);
                    break;
                } else return bad(arg);
            }
        } else urls.push(arg);
    }
    if (urls.items.len == 0) {
        u.errf("curl: no URL specified\ncurl: try 'curl --help' for more information\n", .{});
        return 2;
    }
    o.headers = hdrs.items;
    var body = have_data;
    if (forms.items.len > 0) {
        const boundary = u.allocPrint(u.alloc, "------------------------cmdbox{x}", .{@as(u64, @bitCast(u.nowMonoNanos()))}) catch return 27;
        body = true;
        data = .{};
        if (!buildMultipart(&data, forms.items, boundary)) return bad("--form");
        o.content_type = u.allocPrint(u.alloc, "multipart/form-data; boundary={s}", .{boundary}) catch return 27;
    }
    if (body) upload_body = data.text();
    const is_ftp = urls.items.len > 0 and std.ascii.startsWithIgnoreCase(urls.items[0], "ftp://");
    if (o.upload != null and !is_ftp) {
        upload_body = bulk.Text.openNamed(o.upload.?, 1 << 20) orelse return 26;
        body = true;
    }
    if (o.get and body) {
        const query = upload_body.slice(0, std.math.cast(usize, upload_body.size) orelse return 27);
        for (urls.items, 0..) |url, n| {
            const hash = std.mem.indexOfScalar(u8, url, '#') orelse url.len;
            const sep = if (std.mem.indexOfScalar(u8, url[0..hash], '?') != null) "&" else "?";
            urls.items[n] = u.allocPrint(u.alloc, "{s}{s}{s}", .{ url[0..hash], sep, query }) catch return 27;
        }
        body = false;
        o.method = o.method orelse "GET";
    }
    var dump: ?u.File = null;
    if (o.dump) |path| dump = if (same(path, "-")) u.File{ .fd = 1 } else u.File.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666) orelse return fail(23, "Failed to open {s}", .{path}, o);
    var result: u8 = 0;
    for (urls.items, 0..) |url, n| {
        var out_name: ?[]const u8 = if (n < outputs.items.len) outputs.items[n] else o.output;
        if (out_name == null and o.remote_name) {
            const q = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
            const slash = std.mem.lastIndexOfScalar(u8, url[0..q], '/');
            const base = if (slash) |s| url[s + 1 .. q] else "";
            const after_scheme = std.mem.indexOf(u8, url, "://");
            if (base.len == 0 or (after_scheme != null and slash.? < after_scheme.? + 3)) {
                u.errf("curl: (23) Failure writing output to destination, passed 0 returned 1\n", .{});
                result = 23;
                continue;
            }
            out_name = wget.percent(base) catch base;
        }
        var attempt: usize = 0;
        var r: Result = undefined;
        while (true) {
            r = transfer(url, o, out_name, body, dump);
            if (r.code == 0 or attempt >= o.retry or !(r.code == 7 or r.code == 28 or r.code == 56 or r.code == 52 or (r.code == 22 and (r.status == 408 or r.status == 429 or r.status >= 500)))) break;
            attempt += 1;
            var delay = linux.timespec{ .sec = @intCast(@min(attempt, 10)), .nsec = 0 };
            _ = linux.nanosleep(&delay, null);
        }
        if (o.write_out) |fmt| expand(fmt, r, if (r.url.len > 0) r.url else url);
        if (r.code != 0) result = r.code;
    }
    if (o.cookie_jar) |path| if (!jarSave(path)) {
        _ = fail(23, "Failed writing cookie jar {s}", .{path}, o);
        if (result == 0) result = 23;
    };
    return result;
}

const State = struct {
    o: *Opts,
    urls: *u.Vec([]const u8),
    hdrs: *u.Vec([]const u8),
    forms: *u.Vec([]const u8),
    data: *bulk.Spool,
    have_data: *bool,
    outputs: *u.Vec(?[]const u8),

    fn handle(s: *State, code: u8, v: []const u8) !void {
        const o = s.o;
        switch (code) {
            's' => o.silent = true,
            'P' => o.no_meter = true,
            'S' => o.show_error = true,
            'f' => o.fail = true,
            'W' => {
                o.fail = true;
                o.fail_body = true;
            },
            'L' => o.follow = true,
            'I' => {
                o.head = true;
                o.include = true;
            },
            'i' => o.include = true,
            'v' => o.verbose = true,
            'O' => o.remote_name = true,
            'R' => o.remote_time = true,
            'k' => o.insecure = true,
            'G' => o.get = true,
            'Z' => o.compressed = true,
            '#' => o.progress = true,
            'l' => o.list_only = true,
            '4' => Connection.family = std.os.linux.AF.INET,
            '6' => Connection.family = std.os.linux.AF.INET6,
            'n', 'p' => {},
            'o' => {
                s.outputs.push(v);
                o.output = v;
            },
            'D' => o.dump = v,
            'X' => o.method = v,
            'A' => o.user_agent = v,
            'e' => o.referer = v,
            'u' => o.user = v,
            'x' => o.proxy = v,
            'N' => o.no_proxy = v,
            'r' => o.range = v,
            'b' => {
                jar_on = true;
                if (std.mem.indexOfScalar(u8, v, '=') != null) o.cookie = v else if (v.len > 0) jarLoad(v);
            },
            'c' => {
                jar_on = true;
                o.cookie_jar = v;
            },
            'C' => if (same(v, "-")) {
                o.resume_auto = true;
            } else {
                o.resume_at = try std.fmt.parseInt(u64, v, 10);
            },
            'F' => s.forms.push(v),
            'w' => o.write_out = v,
            'T' => o.upload = v,
            'V' => s.urls.push(v),
            'K' => o.ca_file = v,
            'z' => {
                var t = v;
                if (t.len > 0 and t[0] == '-') {
                    o.time_unmodified = true;
                    t = t[1..];
                }
                o.time_cond = if (u.stat(t, true)) |sb| fmtHttpDate(sb.mtime) else t;
            },
            'H' => {
                if (std.mem.indexOfAny(u8, v, "\r\n") != null) return error.BadHeader;
                s.hdrs.push(v);
            },
            'm' => o.max_time = try seconds(v),
            'Q' => o.connect_timeout = try seconds(v),
            'M' => {
                const n = try std.fmt.parseInt(i64, v, 10);
                o.max_redirs = if (n < 0) std.math.maxInt(usize) else @intCast(n);
            },
            'Y' => o.retry = try std.fmt.parseInt(usize, v, 10),
            'd', 'B', 'U', 'J' => {
                if (code == 'J') o.json = true;
                if (s.have_data.*) s.data.add("&");
                s.have_data.* = true;
                if (code == 'U') {
                    const p = std.mem.indexOfAny(u8, v, "=@") orelse return encodeForm(s.data, v);
                    if (p > 0) for ([_][]const u8{ v[0..p], "=" }) |x| s.data.add(x);
                    if (v[p] == '=') encodeForm(s.data, v[p + 1 ..]) else if (!addFile(s.data, v[p + 1 ..], .encoded)) return error.ReadFailure;
                } else if (v.len > 0 and v[0] == '@') {
                    if (!addFile(s.data, v[1..], if (code == 'd') .joined else .plain)) return error.ReadFailure;
                } else s.data.add(v);
            },
            else => return error.Unknown,
        }
    }
};
