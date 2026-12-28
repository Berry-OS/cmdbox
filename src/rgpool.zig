// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// Several processes for rg. The walk hands out the files, workers search them, and the results are
// printed in the order of the files, as if there was one process. Everything is passed through
// shared memory; pipes tell what is ready.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");

const slots = 2048; // one slow file holds up the others only when these are used up
const room = 32 * 1024; // output of a file; what is longer goes in parts
const batch = 8; // files handed out at a time
const long_name = 4096;

pub fn Pool(comptime Result: type) type {
    return struct {
        const Self = @This();
        // in this order, so that few pages are touched
        const Slot = extern struct {
            name_len: usize,
            worker: usize,
            data_len: usize,
            words_len: usize,
            explicit: bool,
            result: Result,
            name: [long_name]u8,
            words: [2048]u8, // for stderr
            data: [room]u8,
        };
        /// Files start..start + count of the ring, or a part of the output of the last of them.
        const Message = packed struct(u32) { start: u16, count: u15, part: bool = false };
        const State = enum { free, waiting, part, done };

        limit: usize,
        /// In a worker: search a file, printing with u.out, and tell how it went. Fills `result` as far as it is known
        /// when a part of the output is sent.
        work: *const fn (name: []const u8, explicit: bool, result: *Result) void,
        partly: *const fn (result: *Result) void,
        /// In the order of the files; false: enough.
        take: *const fn (result: *const Result, data: []const u8, first: bool, last: bool) bool,

        goes_on: *const fn (result: *const Result) bool,

        ring: []Slot = &.{},
        state: [slots]State = @splat(.free),
        begun: [slots]bool = @splat(false),
        head: usize = 0, // the oldest file whose output is not complete
        tail: usize = 0,
        sent: usize = 0, // up to here they are handed out
        jobs: [2]i32 = .{ -1, -1 },
        ready: [2]i32 = .{ -1, -1 },
        pids: [max_workers]i32 = undefined,
        go: [max_workers]i32 = undefined,
        workers: usize = 0,
        stopped: bool = false,
        hurry: bool = false, // the first file that says "enough" will do, whichever it is
        settled: ?usize = null,
        broken: bool = false, // a worker is gone

        pub const max_workers = 64;

        pub fn start(self: *Self) bool {
            const rc = linux.mmap(null, slots * @sizeOf(Slot), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
            if (!u.ok(rc)) return false;
            const p: [*]align(std.heap.page_size_min) Slot = @ptrFromInt(rc);
            if (!u.ok(linux.pipe2(&self.jobs, .{ .CLOEXEC = true }))) return false;
            if (!u.ok(linux.pipe2(&self.ready, .{ .CLOEXEC = true }))) {
                for (self.jobs) |fd| _ = linux.close(fd);
                return false;
            }
            self.ring = p[0..slots];
            if (self.fork()) return true;
            self.end();
            return false;
        }
        fn fork(self: *Self) bool {
            var go: [2]i32 = undefined;
            if (!u.ok(linux.pipe2(&go, .{ .CLOEXEC = true }))) return false;
            u.flush();
            const parent = linux.getpid();
            const pid = linux.fork();
            if (!u.ok(pid)) {
                for (go) |fd| _ = linux.close(fd);
                return false;
            }
            if (pid == 0) {
                _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
                if (linux.getppid() != parent) linux.exit_group(1);
                _ = linux.close(self.jobs[1]);
                _ = linux.close(self.ready[0]);
                _ = linux.close(go[1]);
                self.serve(go[0]);
            }
            _ = linux.close(go[0]);
            self.pids[self.workers] = @intCast(pid);
            self.go[self.workers] = go[1];
            self.workers += 1;
            return true;
        }

        // -------------------------------------------------------- the worker
        const mine = struct {
            var pool: *Self = undefined;
            var slot: *Slot = undefined;
            var at: Message = undefined; // not told about yet
            var go: i32 = 0;
        };
        fn serve(self: *Self, go: i32) noreturn {
            mine.pool = self;
            mine.go = go;
            u.buffered = true;
            u.sink = collect;
            u.err_sink = collectWords;
            var job: Message = undefined;
            while (readAll(self.jobs[0], std.mem.asBytes(&job))) {
                mine.at = .{ .start = job.start, .count = 0 };
                for (job.start..job.start + job.count) |i| {
                    const s = &self.ring[i];
                    mine.at.count += 1;
                    mine.slot = s;
                    s.worker = self.workers;
                    s.data_len = 0;
                    s.words_len = 0;
                    self.work(s.name[0..s.name_len], s.explicit, &s.result);
                    u.flush();
                }
                if (mine.at.count > 0) tell(false);
            }
            linux.exit_group(0);
        }
        /// The files since the last time are done, except that the last one may go on.
        fn tell(part: bool) void {
            mine.at.part = part;
            _ = linux.write(mine.pool.ready[1], std.mem.asBytes(&mine.at), 4);
            if (part) mine.at = .{ .start = mine.at.start + mine.at.count - 1, .count = 1 };
        }
        fn collect(text: []const u8) void {
            const s = mine.slot;
            var rest = text;
            while (rest.len > 0) {
                if (s.data_len == room) {
                    mine.pool.partly(&s.result);
                    tell(true);
                    var b: [1]u8 = undefined;
                    if (!readAll(mine.go, &b)) linux.exit_group(1);
                    s.data_len = 0;
                }
                const n = @min(rest.len, room - s.data_len);
                @memcpy(s.data[s.data_len..][0..n], rest[0..n]);
                s.data_len += n;
                rest = rest[n..];
            }
        }
        fn collectWords(text: []const u8) void {
            const s = mine.slot;
            if (s.words_len + text.len > s.words.len) {
                _ = linux.write(2, text.ptr, text.len);
                return;
            }
            @memcpy(s.words[s.words_len..][0..text.len], text);
            s.words_len += text.len;
        }

        // -------------------------------------------------------- the parent
        /// Have a file searched; false: enough.
        pub fn add(self: *Self, name: []const u8, explicit: bool) bool {
            while (self.tail - self.head == slots) if (!self.next(true)) return false;
            const i = self.tail % slots;
            const s = &self.ring[i];
            @memcpy(s.name[0..name.len], name);
            s.name_len = name.len;
            s.explicit = explicit;
            self.state[i] = .waiting;
            self.begun[i] = false;
            self.tail += 1;
            if (self.tail - self.sent == batch or self.tail % slots == 0) self.send();
            if (self.tail % 32 == 0) self.listen(0);
            while (self.settled != null or self.head < self.tail and self.state[self.head % slots] != .waiting) if (!self.next(false)) return false;
            return true;
        }
        fn send(self: *Self) void {
            if (self.sent == self.tail) return;
            if (self.workers < self.limit and self.tail - self.head > batch * (self.workers - 1)) _ = self.fork();
            const m = Message{ .start = @intCast(self.sent % slots), .count = @intCast(self.tail - self.sent) };
            _ = linux.write(self.jobs[1], std.mem.asBytes(&m), 4);
            self.sent = self.tail;
        }
        /// Print everything that has been handed out.
        pub fn drain(self: *Self) bool {
            while (self.head < self.tail) if (!self.next(true)) return false;
            return true;
        }
        fn next(self: *Self, wait: bool) bool {
            if (self.stopped) return false;
            if (self.settled) |i| {
                self.stopped = true;
                return self.take(&self.ring[i].result, "", true, true);
            }
            const i = self.head % slots;
            while (self.state[i] == .waiting) {
                if (!wait) return true;
                self.send();
                self.listen(1000);
                if (self.stopped) return false;
                if (self.settled != null) return self.next(true);
            }
            const s = &self.ring[i];
            const last = self.state[i] == .done;
            const more = self.take(&s.result, s.data[0..s.data_len], !self.begun[i], last);
            self.begun[i] = true;
            if (last) {
                if (s.words_len > 0) u.err(s.words[0..s.words_len]);
                self.state[i] = .free;
                self.head += 1;
            } else {
                self.state[i] = .waiting;
                _ = linux.write(self.go[s.worker], "g", 1);
            }
            if (!more) self.stopped = true;
            return more;
        }
        fn listen(self: *Self, ms: i32) void {
            var p = [_]linux.pollfd{.{ .fd = self.ready[0], .events = linux.POLL.IN, .revents = 0 }};
            const n = linux.poll(&p, 1, ms);
            if (!u.ok(n)) return;
            if (n == 0) {
                if (ms > 0) self.checkWorkers();
                return;
            }
            var b: [256]Message = undefined;
            const got = linux.read(self.ready[0], @ptrCast(&b), @sizeOf(@TypeOf(b)));
            if (!u.ok(got)) return;
            for (b[0 .. got / 4]) |x| for (x.start..x.start + x.count) |i| {
                self.state[i] = if (x.part and i + 1 == x.start + x.count) .part else .done;
                if (self.hurry and self.state[i] == .done and !self.goes_on(&self.ring[i].result)) self.settled = i;
            };
        }
        fn checkWorkers(self: *Self) void {
            for (self.pids[0..self.workers]) |pid| {
                var status: u32 = 0;
                if (linux.waitpid(pid, &status, linux.W.NOHANG) == 0) continue;
                self.stopped = true;
                self.broken = true;
            }
        }
        pub fn end(self: *Self) void {
            if (self.stopped) for (self.pids[0..self.workers]) |pid| {
                _ = linux.kill(pid, .KILL);
            };
            for (self.jobs) |fd| _ = linux.close(fd);
            for (self.go[0..self.workers]) |fd| _ = linux.close(fd);
            for (self.pids[0..self.workers]) |pid| {
                var status: u32 = 0;
                while (u.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
            }
            for (self.ready) |fd| _ = linux.close(fd);
            _ = linux.munmap(@ptrCast(@alignCast(self.ring.ptr)), slots * @sizeOf(Slot));
            self.workers = 0;
        }
    };
}

fn readAll(fd: i32, b: []u8) bool {
    while (true) {
        const n = linux.read(fd, b.ptr, b.len);
        if (u.ok(n)) return n == b.len; // written in one piece, at most a pipe's worth
        if (u.errno(n) != .INTR) return false;
    }
}
/// The processors this process may use.
pub fn processors() usize {
    var set: linux.cpu_set_t = undefined;
    if (!u.ok(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &set))) return 1;
    var n: usize = 0;
    for (set) |w| n += @popCount(w);
    return @max(n, 1);
}
