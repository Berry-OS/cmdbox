// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// jq: the interpreter, its functions and the command line. Values are in jqvalue.zig, the language
// in jqlang.zig, the functions written in jq in jq_prelude.jq.
//
// An expression gives any number of results: eval() calls back for each of them. Most expressions
// give exactly one; those are computed by one() without callbacks.
const std = @import("std");
const linux = std.os.linux;
const u = @import("util.zig");
const val = @import("jqvalue.zig");
const lang = @import("jqlang.zig");
const pcre = @import("pcre.zig");
const c = @cImport({
    @cInclude("math.h");
    @cInclude("time.h");
    @cInclude("stdlib.h");
});
const Value = val.Value;
const Node = lang.Node;
const Env = lang.Env;
const same = u.same;

const E = error{ Raise, Break, Halt };
var thrown: Value = .null;
var target: usize = 0; // of a break
var labels: usize = 0;
var stack_end: usize = 0;

/// Where a value comes from, while path() is at work.
const Path = struct { up: ?*const Path, key: Value };
// told apart by their addresses, so they must not be merged as equal constants
var root = Path{ .up = null, .key = .null };
var nowhere = Path{ .up = null, .key = .null };
const Item = struct {
    v: Value,
    p: ?*const Path = null, // null: nobody asked

    /// A new value, that is no part of the input.
    fn made(self: Item, v: Value) Item {
        return .{ .v = v, .p = if (self.p == null) null else &nowhere };
    }
    fn child(self: Item, key: Value, v: Value) Item {
        return .{ .v = v, .p = if (self.p) |p| val.create(Path, .{ .up = p, .key = key }) else null };
    }
};
const Cb = struct { f: *const fn (*const Cb, Item) E!void };
inline fn give(cb: *const Cb, it: Item) E!void {
    return cb.f(cb, it);
}
fn raise(comptime fmt: []const u8, args: anytype) E {
    thrown = .{ .str = val.dupe(u.allocPrint(u.alloc, fmt, args) catch "") };
    return error.Raise;
}
/// `kind (value)`, the value cut to a few characters.
fn about(v: Value) []const u8 {
    return u.allocPrint(u.alloc, "{s} ({s})", .{ v.kind(), brief(v) }) catch "";
}
fn brief(v: Value) []const u8 {
    return shortened(v, 14);
}
fn shortened(v: Value, most: usize) []const u8 {
    const t = val.json(v);
    if (t.len <= most) return t;
    var n: usize = most - 3;
    while (n > 0 and t[n] & 0xc0 == 0x80) n -= 1;
    return std.mem.concat(u.alloc, u8, &.{ t[0..n], "..." }) catch "";
}

// ---------------------------------------------------------------- evaluation
fn up(env: ?*const Env, steps: usize) *const Env {
    var e = env.?;
    for (0..steps) |_| e = e.up.?;
    return e;
}
fn link(env: ?*const Env, x: @FieldType(Env, "u")) *const Env {
    return val.create(Env, .{ .up = env, .u = x });
}
fn one(n: *const Node, env: ?*const Env, in: Item) E!Item {
    switch (n.k) {
        .identity => return in,
        .constant => |v| return in.made(v),
        .variable => |s| return in.made(up(env, s).u.value),
        .index => |x| {
            const key = try value(x.key, env, in.v);
            return access(try one(x.of, env, in), key);
        },
        .slice => |x| {
            const from: Value = if (x.from) |f| try value(f, env, in.v) else .null;
            const to: Value = if (x.to) |t| try value(t, env, in.v) else .null;
            return access(try one(x.of, env, in), range(from, to));
        },
        .pipe => |x| return one(x[1], env, try one(x[0], env, in)),
        .text => |x| {
            var o = u.Vec(u8).init(u.alloc);
            defer o.deinit();
            var i = x.parts.len;
            const list = val.alloc([]const u8, i);
            while (i > 0) {
                i -= 1;
                list[i] = (try value(x.parts[i], env, in.v)).str;
            }
            for (list) |s| o.pushSlice(s);
            return in.made(val.string(o.items));
        },
        .format => |f| return in.made(.{ .str = try format(f, in.v) }),
        .array => |x| {
            const a = val.array(0);
            if (x) |body| {
                const C = struct {
                    cb: Cb = .{ .f = go },
                    a: *val.Arr,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        self.a.push(it.v);
                    }
                };
                const k = C{ .a = a };
                try eval(body, env, .{ .v = in.v }, &k.cb);
            }
            return in.made(.{ .arr = a });
        },
        .object => |l| {
            const o = val.object();
            for (l) |e| {
                const key = try value(e[0], env, in.v);
                const v = try value(e[1], env, in.v);
                if (key != .str) return raise("Cannot use {s} as object key", .{about(key)});
                o.put(key.str, v);
            }
            return in.made(.{ .obj = o });
        },
        .neg => |x| return in.made(try negate(try value(x, env, in.v))),
        .binary => |x| {
            const b = try value(x.b, env, in.v);
            return in.made(try binary(x.op, try value(x.a, env, in.v), b));
        },
        .both => |x| return in.made(Value.of((try value(x[0], env, in.v)).truthy() and (try value(x[1], env, in.v)).truthy())),
        .either => |x| return in.made(Value.of((try value(x[0], env, in.v)).truthy() or (try value(x[1], env, in.v)).truthy())),
        .alternative => |x| {
            const a = try one(x[0], env, in);
            return if (a.v.truthy()) a else one(x[1], env, in);
        },
        .cond => |x| {
            if ((try value(x.c, env, in.v)).truthy()) return one(x.yes, env, in);
            return if (x.no) |no| one(no, env, in) else in;
        },
        .assign => |x| return in.made(try assign(x.to, env, in.v, try value(x.from, env, in.v))),
        .modify => |x| return in.made(try modify(x.to, env, in.v, .{ .f = x.f, .env = env })),
        .arith => |x| return in.made(try modify(x.to, env, in.v, .{ .op = x.op, .right = try value(x.from, env, in.v), .arith = true })),
        .reduce => |x| return reduce(x, env, in, try one(x.init, env, in)),
        .define => |x| return one(x.rest, link(env, .{ .def = .{ .def = x.def, .home = null } }), in),
        .native => |x| {
            var args: [3]Value = undefined;
            for (x.args, 0..) |a, i| args[i] = try value(a, env, in.v);
            return in.made(try natives[x.index].f(in.v, args[0..x.args.len]));
        },
        .special => |x| switch (x.what) {
            .@"error" => {
                thrown = in.v;
                return error.Raise;
            },
            .error_with => {
                thrown = try value(x.args[0], env, in.v);
                return error.Raise;
            },
            .input => return in.made(try nextInput() orelse return raise("break", .{})),
            .input_line_number => return in.made(Value.int(input.lines())),
            .debug => {
                const l = val.arrayOf(&.{ .{ .str = "DEBUG:" }, in.v });
                u.flush();
                u.err(val.json(l));
                u.err("\n");
                return in;
            },
            .halt => {
                exit_code = 0;
                return error.Halt;
            },
            .builtins => {
                const a = val.array(200);
                for (natives) |f| if (f.name[0] != '_') a.push(.{ .str = u.allocPrint(u.alloc, "{s}/{d}", .{ f.name, f.args }) catch "" });
                lang.eachPrelude(a);
                for ([_][]const u8{ "empty/0", "error/0", "error/1", "path/1", "select/1", "limit/2", "skip/2", "first/1", "last/1", "input/0", "getpath/1", "range/3", "recurse/0", "debug/0", "halt/0", "builtins/0", "input_line_number/0" }) |s| a.push(.{ .str = s });
                return in.made(.{ .arr = a });
            },
            .getpath => return getPath(in, try value(x.args[0], env, in.v)),
            else => unreachable,
        },
        else => unreachable,
    }
}
/// One value, without its path.
inline fn value(n: *const Node, env: ?*const Env, in: Value) E!Value {
    return switch (n.k) {
        .constant => |v| v,
        .identity => in,
        else => (try one(n, env, .{ .v = in })).v,
    };
}
/// Calls `f` for every result of `n`; quick if there is only one.
inline fn each(n: *const Node, env: ?*const Env, in: Item, cb: *const Cb) E!void {
    if (n.single) return give(cb, try one(n, env, in));
    return eval(n, env, in, cb);
}
fn eval(n_in: *const Node, env_in: ?*const Env, in_in: Item, cb: *const Cb) E!void {
    var n = n_in;
    var env = env_in;
    var in = in_in;
    if (@frameAddress() < stack_end) return raise("too much recursion", .{});
    while (true) {
        if (n.single) return give(cb, try one(n, env, in));
        switch (n.k) {
            .pipe => |x| {
                if (x[0].single) {
                    in = try one(x[0], env, in);
                    n = x[1];
                    continue;
                }
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    n: *const Node,
                    env: ?*const Env,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        return each(self.n, self.env, it, self.out);
                    }
                };
                const k = C{ .out = cb, .n = x[1], .env = env };
                return eval(x[0], env, in, &k.cb);
            },
            .comma => |x| {
                try each(x[0], env, in, cb);
                n = x[1];
            },
            .cond => |x| {
                if (x.c.single) {
                    if ((try value(x.c, env, in.v)).truthy()) n = x.yes else if (x.no) |no| n = no else return give(cb, in);
                    continue;
                }
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    yes: *const Node,
                    no: ?*const Node,
                    env: ?*const Env,
                    in: Item,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        if (it.v.truthy()) return each(self.yes, self.env, self.in, self.out);
                        if (self.no) |no| return each(no, self.env, self.in, self.out);
                        return give(self.out, self.in);
                    }
                };
                const k = C{ .out = cb, .yes = x.yes, .no = x.no, .env = env, .in = in };
                return eval(x.c, env, .{ .v = in.v }, &k.cb);
            },
            .define => |x| {
                env = link(env, .{ .def = .{ .def = x.def, .home = null } });
                n = x.rest;
            },
            .closure => |s| {
                const k = up(env, s).u.closure;
                n = k.node;
                env = k.env;
            },
            .call => |x| {
                const home: *const Env = x.home orelse up(env, x.steps);
                const def = home.u.def.def;
                var e: ?*const Env = home;
                var simple = true;
                for (def.params, x.args) |p, a| {
                    if (p.variable and !a.single) simple = false;
                }
                if (!simple) return callWith(def, 0, home, x.args, env, in, cb);
                for (def.params, x.args) |p, a| {
                    e = link(e, if (p.variable) .{ .value = try value(a, env, in.v) } else closureOf(a, env));
                }
                env = e;
                n = def.body;
            },
            .iterate => |of| {
                if (of.single) return iterate(try one(of, env, in), cb);
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        return iterate(it, self.out);
                    }
                };
                const k = C{ .out = cb };
                return eval(of, env, in, &k.cb);
            },
            .index => |x| {
                // for every key, every value
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    of: *const Node,
                    env: ?*const Env,
                    in: Item,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        const D = struct {
                            cb: Cb = .{ .f = @This().go2 },
                            out: *const Cb,
                            key: Value,
                            fn go2(q: *const Cb, of: Item) E!void {
                                const s: *const @This() = @alignCast(@fieldParentPtr("cb", q));
                                return give(s.out, try access(of, s.key));
                            }
                        };
                        const k = D{ .out = self.out, .key = it.v };
                        return each(self.of, self.env, self.in, &k.cb);
                    }
                };
                const k = C{ .out = cb, .of = x.of, .env = env, .in = in };
                return each(x.key, env, .{ .v = in.v }, &k.cb);
            },
            .slice => |x| {
                const nothing = Node{ .k = .{ .constant = .null }, .single = true };
                const nodes = [_]*const Node{ x.from orelse &nothing, x.to orelse &nothing };
                const C = struct {
                    cb: Many = .{ .f = go },
                    out: *const Cb,
                    of: *const Node,
                    env: ?*const Env,
                    in: Item,
                    fn go(p: *const Many, v: []const Value) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        const D = struct {
                            cb: Cb = .{ .f = @This().go2 },
                            out: *const Cb,
                            key: Value,
                            fn go2(q: *const Cb, of: Item) E!void {
                                const s: *const @This() = @alignCast(@fieldParentPtr("cb", q));
                                return give(s.out, try access(of, s.key));
                            }
                        };
                        const k = D{ .out = self.out, .key = range(v[0], v[1]) };
                        return each(self.of, self.env, self.in, &k.cb);
                    }
                };
                const k = C{ .out = cb, .of = x.of, .env = env, .in = in };
                return product(&nodes, false, env, in.v, &k.cb);
            },
            .text => |x| {
                const C = struct {
                    cb: Many = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    fn go(p: *const Many, v: []const Value) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        var o = u.Vec(u8).init(u.alloc);
                        for (v) |s| o.pushSlice(s.str);
                        const s = val.string(o.items);
                        o.deinit();
                        return give(self.out, self.in.made(s));
                    }
                };
                const k = C{ .out = cb, .in = in };
                return product(x.parts, true, env, in.v, &k.cb);
            },
            .object => |l| {
                const nodes = val.alloc(*const Node, 2 * l.len);
                for (l, 0..) |e, i| {
                    nodes[2 * i] = e[0];
                    nodes[2 * i + 1] = e[1];
                }
                const C = struct {
                    cb: Many = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    fn go(p: *const Many, v: []const Value) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        const o = val.object();
                        var i: usize = 0;
                        while (i < v.len) : (i += 2) {
                            if (v[i] != .str) return raise("Cannot use {s} as object key", .{about(v[i])});
                            o.put(v[i].str, v[i + 1]);
                        }
                        return give(self.out, self.in.made(.{ .obj = o }));
                    }
                };
                const k = C{ .out = cb, .in = in };
                return product(nodes, false, env, in.v, &k.cb);
            },
            .binary => |x| {
                const nodes = [_]*const Node{ x.a, x.b };
                const C = struct {
                    cb: Many = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    op: lang.Op,
                    fn go(p: *const Many, v: []const Value) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        return give(self.out, self.in.made(try binary(self.op, v[0], v[1])));
                    }
                };
                const k = C{ .out = cb, .in = in, .op = x.op };
                return product(&nodes, true, env, in.v, &k.cb);
            },
            .native => |x| {
                const C = struct {
                    cb: Many = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    index: usize,
                    fn go(p: *const Many, v: []const Value) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        return give(self.out, self.in.made(try natives[self.index].f(self.in.v, v)));
                    }
                };
                const k = C{ .out = cb, .in = in, .index = x.index };
                return product(x.args, true, env, in.v, &k.cb);
            },
            .neg => |x| {
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        return give(self.out, self.in.made(try negate(it.v)));
                    }
                };
                const k = C{ .out = cb, .in = in };
                return eval(x, env, .{ .v = in.v }, &k.cb);
            },
            .both, .either => |x| {
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    env: ?*const Env,
                    b: *const Node,
                    stop: bool, // the value of the left side that decides
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        if (it.v.truthy() == self.stop) return give(self.out, self.in.made(Value.of(self.stop)));
                        const D = struct {
                            cb: Cb = .{ .f = @This().go2 },
                            out: *const Cb,
                            in: Item,
                            fn go2(q: *const Cb, r: Item) E!void {
                                const s: *const @This() = @alignCast(@fieldParentPtr("cb", q));
                                return give(s.out, s.in.made(Value.of(r.v.truthy())));
                            }
                        };
                        const k = D{ .out = self.out, .in = self.in };
                        return each(self.b, self.env, .{ .v = self.in.v }, &k.cb);
                    }
                };
                const k = C{ .out = cb, .in = in, .env = env, .b = x[1], .stop = n.k == .either };
                return each(x[0], env, .{ .v = in.v }, &k.cb);
            },
            .alternative => |x| {
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    found: *bool,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        if (!it.v.truthy()) return;
                        self.found.* = true;
                        return give(self.out, it);
                    }
                };
                var found = false;
                const k = C{ .out = cb, .found = &found };
                try each(x[0], env, in, &k.cb);
                if (found) return;
                n = x[1];
            },
            .assign, .arith => {
                const from = if (n.k == .assign) n.k.assign.from else n.k.arith.from;
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    env: ?*const Env,
                    n: *const Node,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        return give(self.out, self.in.made(switch (self.n.k) {
                            .assign => |x| try assign(x.to, self.env, self.in.v, it.v),
                            .arith => |x| try modify(x.to, self.env, self.in.v, .{ .op = x.op, .right = it.v, .arith = true }),
                            else => unreachable,
                        }));
                    }
                };
                const k = C{ .out = cb, .in = in, .env = env, .n = n };
                return eval(from, env, .{ .v = in.v }, &k.cb);
            },
            .attempt => |x| {
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    passed: *bool,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        give(self.out, it) catch |e| {
                            self.passed.* = true; // not our business
                            return e;
                        };
                    }
                };
                var passed = false;
                const k = C{ .out = cb, .passed = &passed };
                each(x.body, env, in, &k.cb) catch |e| {
                    if (e != error.Raise or passed) return e;
                    const handler = x.handler orelse return;
                    in = in.made(thrown);
                    n = handler;
                    continue;
                };
                return;
            },
            .bind => |x| {
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    env: ?*const Env,
                    to: *const lang.Patterns,
                    body: *const Node,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        const D = struct {
                            cb: Bound = .{ .f = @This().go2 },
                            c: *const C,
                            fn go2(q: *const Bound, e: ?*const Env) E!void {
                                const s: *const @This() = @alignCast(@fieldParentPtr("cb", q));
                                return each(s.c.body, e, s.c.in, s.c.out);
                            }
                            const C = @typeInfo(@TypeOf(self)).pointer.child;
                        };
                        const k = D{ .c = self };
                        return bind(self.to, it.v, self.env, self.in.v, &k.cb);
                    }
                };
                // a plain variable: no detour
                if (x.from.single and x.to.list.len == 1 and x.to.list[0].* == .variable) {
                    env = link(env, .{ .value = try value(x.from, env, in.v) });
                    n = x.body;
                    continue;
                }
                const k = C{ .out = cb, .in = in, .env = env, .to = &n.k.bind.to, .body = x.body };
                return each(x.from, env, .{ .v = in.v }, &k.cb);
            },
            .reduce => |x| {
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    env: ?*const Env,
                    n: *const Node,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        return give(self.out, try reduce(self.n.k.reduce, self.env, self.in, it));
                    }
                };
                const k = C{ .out = cb, .in = in, .env = env, .n = n };
                return eval(x.init, env, in, &k.cb);
            },
            .foreach => |x| {
                const C = struct {
                    cb: Cb = .{ .f = go },
                    out: *const Cb,
                    in: Item,
                    env: ?*const Env,
                    n: *const Node,
                    fn go(p: *const Cb, it: Item) E!void {
                        const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                        return foreach(self.n, self.env, self.in, it, self.out);
                    }
                };
                const k = C{ .out = cb, .in = in, .env = env, .n = n };
                return each(x.init, env, in, &k.cb);
            },
            .label => |body| {
                labels += 1;
                const id = labels;
                each(body, link(env, .{ .label = id }), in, cb) catch |e| {
                    if (e == error.Break and target == id) return;
                    return e;
                };
                return;
            },
            .leave => |s| {
                target = up(env, s).u.label;
                return error.Break;
            },
            .special => |x| switch (x.what) {
                .empty => return,
                .path => {
                    const C = struct {
                        cb: Cb = .{ .f = go },
                        out: *const Cb,
                        in: Item,
                        fn go(p: *const Cb, it: Item) E!void {
                            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                            return give(self.out, self.in.made(try pathValue(it)));
                        }
                    };
                    const k = C{ .out = cb, .in = in };
                    return each(x.args[0], env, .{ .v = in.v, .p = &root }, &k.cb);
                },
                .select => {
                    if (x.args[0].single) {
                        if ((try value(x.args[0], env, in.v)).truthy()) return give(cb, in);
                        return;
                    }
                    const C = struct {
                        cb: Cb = .{ .f = go },
                        out: *const Cb,
                        in: Item,
                        fn go(p: *const Cb, it: Item) E!void {
                            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                            if (it.v.truthy()) return give(self.out, self.in);
                        }
                    };
                    const k = C{ .out = cb, .in = in };
                    return eval(x.args[0], env, .{ .v = in.v }, &k.cb);
                },
                .first => return limited(x.args[0], env, in, 1, cb),
                .last => {
                    const C = struct {
                        cb: Cb = .{ .f = go },
                        last: *?Item,
                        fn go(p: *const Cb, it: Item) E!void {
                            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                            self.last.* = it;
                        }
                    };
                    var last: ?Item = null;
                    const k = C{ .last = &last };
                    try each(x.args[0], env, in, &k.cb);
                    return if (last) |l| give(cb, l);
                },
                .limit, .skip => {
                    const C = struct {
                        cb: Cb = .{ .f = go },
                        out: *const Cb,
                        in: Item,
                        env: ?*const Env,
                        f: *const Node,
                        limit: bool,
                        fn go(p: *const Cb, it: Item) E!void {
                            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                            const count = it.v.float();
                            if (val.compare(it.v, .{ .num = 0 }) == .lt) return raise("{s} doesn't support negative count", .{@as([]const u8, if (self.limit) "limit" else "skip")});
                            if (self.limit) return if (val.compare(it.v, .{ .num = 0 }) == .gt) limited(self.f, self.env, self.in, count, self.out);
                            const D = struct {
                                cb: Cb = .{ .f = @This().go2 },
                                out: *const Cb,
                                left: *f64,
                                fn go2(q: *const Cb, r: Item) E!void {
                                    const s: *const @This() = @alignCast(@fieldParentPtr("cb", q));
                                    if (s.left.* > 0) s.left.* -= 1 else return give(s.out, r);
                                }
                            };
                            var left = count;
                            const k = D{ .out = self.out, .left = &left };
                            return each(self.f, self.env, self.in, &k.cb);
                        }
                    };
                    const k = C{ .out = cb, .in = in, .env = env, .f = x.args[1], .limit = x.what == .limit };
                    return each(x.args[0], env, .{ .v = in.v }, &k.cb);
                },
                .getpath => {
                    const C = struct {
                        cb: Cb = .{ .f = go },
                        out: *const Cb,
                        in: Item,
                        fn go(p: *const Cb, it: Item) E!void {
                            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                            return give(self.out, try getPath(self.in, it.v));
                        }
                    };
                    const k = C{ .out = cb, .in = in };
                    return eval(x.args[0], env, .{ .v = in.v }, &k.cb);
                },
                .error_with => {
                    const C = struct {
                        cb: Cb = .{ .f = go },
                        fn go(_: *const Cb, it: Item) E!void {
                            thrown = it.v;
                            return error.Raise;
                        }
                    };
                    const k = C{};
                    return eval(x.args[0], env, .{ .v = in.v }, &k.cb);
                },
                .recurse => return recurse(in, cb),
                .range => {
                    const C = struct {
                        cb: Many = .{ .f = go },
                        out: *const Cb,
                        in: Item,
                        fn go(p: *const Many, v: []const Value) E!void {
                            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                            if (!v[0].isNumber() or !v[1].isNumber()) return raise("Range bounds must be numeric", .{});
                            if (!v[2].isNumber()) return raise("{s} and {s} cannot be added", .{ about(v[0]), about(v[2]) });
                            var i = v[0].float();
                            const to = v[1].float();
                            const by = v[2].float();
                            while (if (by > 0) i < to else by < 0 and i > to) : (i += by) try give(self.out, self.in.made(.{ .num = i }));
                        }
                    };
                    const k = C{ .out = cb, .in = in };
                    return product(x.args, false, env, in.v, &k.cb);
                },
                else => unreachable,
            },
            else => unreachable,
        }
    }
}
fn closureOf(a: *const Node, env: ?*const Env) @FieldType(Env, "u") {
    // a parameter that is only handed on: no chain of chains
    if (a.k == .closure) return up(env, a.k.closure).u;
    return .{ .closure = .{ .node = a, .env = env } };
}
/// A call whose `$x` parameters have several values.
fn callWith(def: *const lang.Def, i_in: usize, e_in: ?*const Env, args: []const *Node, env: ?*const Env, in: Item, cb: *const Cb) E!void {
    var i = i_in;
    var e = e_in;
    while (i < args.len) : (i += 1) {
        if (def.params[i].variable) {
            const C = struct {
                cb: Cb = .{ .f = go },
                def: *const lang.Def,
                i: usize,
                e: ?*const Env,
                args: []const *Node,
                env: ?*const Env,
                in: Item,
                out: *const Cb,
                fn go(p: *const Cb, it: Item) E!void {
                    const s: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                    return callWith(s.def, s.i + 1, link(s.e, .{ .value = it.v }), s.args, s.env, s.in, s.out);
                }
            };
            const k = C{ .def = def, .i = i, .e = e, .args = args, .env = env, .in = in, .out = cb };
            return each(args[i], env, .{ .v = in.v }, &k.cb);
        }
        e = link(e, closureOf(args[i], env));
    }
    return eval(def.body, e, in, cb);
}
/// All combinations of the results of several expressions.
const Many = struct { f: *const fn (*const Many, []const Value) E!void };
fn product(nodes: []const *const Node, last_first: bool, env: ?*const Env, in: Value, cb: *const Many) E!void {
    const values = val.alloc(Value, nodes.len);
    return combine(nodes, values, 0, last_first, env, in, cb);
}
fn combine(nodes: []const *const Node, values: []Value, done_in: usize, last_first: bool, env: ?*const Env, in: Value, cb: *const Many) E!void {
    var done = done_in;
    while (done < nodes.len) : (done += 1) {
        const i = if (last_first) nodes.len - 1 - done else done;
        if (nodes[i].single) {
            values[i] = try value(nodes[i], env, in);
            continue;
        }
        const C = struct {
            cb: Cb = .{ .f = go },
            nodes: []const *const Node,
            values: []Value,
            done: usize,
            i: usize,
            last_first: bool,
            env: ?*const Env,
            in: Value,
            out: *const Many,
            fn go(p: *const Cb, it: Item) E!void {
                const s: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                s.values[s.i] = it.v;
                return combine(s.nodes, s.values, s.done + 1, s.last_first, s.env, s.in, s.out);
            }
        };
        const k = C{ .nodes = nodes, .values = values, .done = done, .i = i, .last_first = last_first, .env = env, .in = in, .out = cb };
        return eval(nodes[i], env, .{ .v = in }, &k.cb);
    }
    // the caller of an inner round may change them
    const all = val.alloc(Value, values.len);
    @memcpy(all, values);
    return cb.f(cb, all);
}
fn limited(f: *const Node, env: ?*const Env, in: Item, count: f64, cb: *const Cb) E!void {
    const C = struct {
        cb: Cb = .{ .f = go },
        out: *const Cb,
        left: *f64,
        id: usize,
        fn go(p: *const Cb, it: Item) E!void {
            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
            self.left.* -= 1;
            const last = self.left.* <= 0;
            try give(self.out, it);
            if (last) {
                target = self.id;
                return error.Break;
            }
        }
    };
    labels += 1;
    var left = count;
    const k = C{ .out = cb, .left = &left, .id = labels };
    each(f, env, in, &k.cb) catch |e| {
        if (e == error.Break and target == k.id) return;
        return e;
    };
}
fn iterate(it: Item, cb: *const Cb) E!void {
    if (it.p == &nowhere) return raise("Invalid path expression near attempt to iterate through {s}", .{val.json(it.v)});
    switch (it.v) {
        .arr => |a| {
            const n = a.items().len;
            for (0..n) |i| try give(cb, it.child(Value.int(i), a.items()[i]));
        },
        .obj => |o| {
            const n = o.items().len;
            for (0..n) |i| {
                const e = o.items()[i];
                try give(cb, it.child(.{ .str = e.key }, e.val));
            }
        },
        else => return raise("Cannot iterate over {s}", .{about(it.v)}),
    }
}
fn recurse(it: Item, cb: *const Cb) E!void {
    if (@frameAddress() < stack_end) return raise("too much recursion", .{});
    try give(cb, it);
    if (it.v != .arr and it.v != .obj) return;
    const C = struct {
        cb: Cb = .{ .f = go },
        out: *const Cb,
        fn go(p: *const Cb, x: Item) E!void {
            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
            return recurse(x, self.out);
        }
    };
    const k = C{ .out = cb };
    return iterate(it, &k.cb);
}

// ---- variables
const Bound = struct { f: *const fn (*const Bound, ?*const Env) E!void };
fn bind(to: *const lang.Patterns, v: Value, env: ?*const Env, in: Value, cb: *const Bound) E!void {
    const slots = val.alloc(Value, to.count);
    for (to.list, 0..) |p, i| {
        @memset(slots, .null);
        const C = struct {
            cb: Match = .{ .f = go },
            slots: []Value,
            env: ?*const Env,
            out: *const Bound,
            fn go(q: *const Match) E!void {
                const self: *const @This() = @alignCast(@fieldParentPtr("cb", q));
                var e = self.env;
                for (self.slots) |x| e = link(e, .{ .value = x });
                return self.out.f(self.out, e);
            }
        };
        const k = C{ .slots = slots, .env = env, .out = cb };
        match(p, v, slots, env, in, &k.cb) catch |e| {
            // with ?// an error, also one of the body, leads to the next pattern
            if (e == error.Raise and i + 1 < to.list.len) continue;
            return e;
        };
        return;
    }
}
const Match = struct { f: *const fn (*const Match) E!void };
fn match(p: *const lang.Pattern, v: Value, slots: []Value, env: ?*const Env, in: Value, then: *const Match) E!void {
    switch (p.*) {
        .variable => |i| {
            slots[i] = v;
            return then.f(then);
        },
        .array => |l| return matchArray(l, 0, v, slots, env, in, then),
        .object => |l| return matchObject(l, v, slots, env, in, then),
    }
}
fn matchArray(l: []const *lang.Pattern, i: usize, v: Value, slots: []Value, env: ?*const Env, in: Value, then: *const Match) E!void {
    if (i == l.len) return then.f(then);
    const C = struct {
        cb: Match = .{ .f = go },
        l: []const *lang.Pattern,
        i: usize,
        v: Value,
        slots: []Value,
        env: ?*const Env,
        in: Value,
        then: *const Match,
        fn go(q: *const Match) E!void {
            const s: *const @This() = @alignCast(@fieldParentPtr("cb", q));
            return matchArray(s.l, s.i + 1, s.v, s.slots, s.env, s.in, s.then);
        }
    };
    const k = C{ .l = l, .i = i, .v = v, .slots = slots, .env = env, .in = in, .then = then };
    if (v != .arr and v != .null) return raise("Cannot index {s} with number", .{v.kind()});
    return match(l[i], try index(v, Value.int(i)), slots, env, in, &k.cb);
}
fn matchObject(l: []const lang.Pattern.Field, v: Value, slots: []Value, env: ?*const Env, in: Value, then: *const Match) E!void {
    if (l.len == 0) return then.f(then);
    const C = struct {
        cb: Cb = .{ .f = go },
        rest: Match = .{ .f = goOn },
        l: []const lang.Pattern.Field,
        v: Value,
        slots: []Value,
        env: ?*const Env,
        in: Value,
        then: *const Match,
        fn go(q: *const Cb, key: Item) E!void {
            const s: *const @This() = @alignCast(@fieldParentPtr("cb", q));
            if (key.v != .str) return raise("Cannot index {s} with {s}", .{ s.v.kind(), key.v.kind() });
            const x = try index(s.v, key.v);
            if (s.l[0].variable) |i| s.slots[i] = x;
            if (s.l[0].sub) |sub| return match(sub, x, s.slots, s.env, s.in, &s.rest);
            return goOn(&s.rest);
        }
        fn goOn(q: *const Match) E!void {
            const s: *const @This() = @alignCast(@fieldParentPtr("rest", q));
            return matchObject(s.l[1..], s.v, s.slots, s.env, s.in, s.then);
        }
    };
    const k = C{ .l = l, .v = v, .slots = slots, .env = env, .in = in, .then = then };
    return each(l[0].key, env, .{ .v = in }, &k.cb);
}
fn reduce(x: @FieldType(lang.Kind, "reduce"), env: ?*const Env, in: Item, start: Item) E!Item {
    const C = struct {
        cb: Cb = .{ .f = go },
        bound: Bound = .{ .f = step },
        last: Cb = .{ .f = keep },
        x: *const @FieldType(lang.Kind, "reduce"),
        env: ?*const Env,
        in: Value,
        state: Item,
        new: Item = undefined,
        fn go(p: *const Cb, it: Item) E!void {
            const self: *@This() = @alignCast(@constCast(@as(*const @This(), @alignCast(@fieldParentPtr("cb", p)))));
            if (self.x.to.list.len == 1 and self.x.to.list[0].* == .variable) return step(&self.bound, link(self.env, .{ .value = it.v }));
            return bind(&self.x.to, it.v, self.env, self.in, &self.bound);
        }
        fn step(p: *const Bound, e: ?*const Env) E!void {
            const self: *@This() = @alignCast(@constCast(@as(*const @This(), @alignCast(@fieldParentPtr("bound", p)))));
            if (self.x.update.single) {
                self.state = try one(self.x.update, e, self.state);
                return;
            }
            self.new = self.state.made(.null);
            try eval(self.x.update, e, self.state, &self.last);
            self.state = self.new;
        }
        fn keep(p: *const Cb, it: Item) E!void {
            const self: *@This() = @alignCast(@constCast(@as(*const @This(), @alignCast(@fieldParentPtr("last", p)))));
            self.new = it;
        }
    };
    var k = C{ .x = &x, .env = env, .in = in.v, .state = start };
    try each(x.from, env, .{ .v = in.v }, &k.cb);
    return k.state;
}
fn foreach(n: *const Node, env: ?*const Env, in: Item, start: Item, out: *const Cb) E!void {
    const C = struct {
        cb: Cb = .{ .f = go },
        bound: Bound = .{ .f = step },
        n: *const Node,
        env: ?*const Env,
        in: Value,
        state: Item,
        out: *const Cb,
        fn go(p: *const Cb, it: Item) E!void {
            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
            return bind(&self.n.k.foreach.to, it.v, self.env, self.in, &self.bound);
        }
        fn step(p: *const Bound, e: ?*const Env) E!void {
            const self: *@This() = @alignCast(@constCast(@as(*const @This(), @alignCast(@fieldParentPtr("bound", p)))));
            const D = struct {
                cb: Cb = .{ .f = @This().go2 },
                state: *Item,
                extract: ?*const Node,
                e: ?*const Env,
                out: *const Cb,
                fn go2(q: *const Cb, it: Item) E!void {
                    const s: *const @This() = @alignCast(@fieldParentPtr("cb", q));
                    s.state.* = it;
                    return if (s.extract) |x| each(x, s.e, it, s.out) else give(s.out, it);
                }
            };
            const k = D{ .state = &self.state, .extract = self.n.k.foreach.extract, .e = e, .out = self.out };
            const old = self.state;
            self.state.v = .null; // what stays if the update is empty
            return each(self.n.k.foreach.update, e, old, &k.cb);
        }
    };
    var k = C{ .n = n, .env = env, .in = in.v, .state = start, .out = out };
    return each(n.k.foreach.from, env, .{ .v = in.v }, &k.cb);
}

// ---------------------------------------------------------------- operators
fn negate(v: Value) E!Value {
    if (!v.isNumber()) return raise("{s} cannot be negated", .{about(v)});
    if (v == .num and v.num == 0) return .{ .num = 0 };
    return val.negated(v);
}
fn whole(f: f64) i64 {
    if (std.math.isNan(f)) return 0;
    if (f >= 9.2233720368547758e18) return std.math.maxInt(i64);
    if (f <= -9.2233720368547758e18) return std.math.minInt(i64);
    return @intFromFloat(f);
}
fn binary(op: lang.Op, a: Value, b: Value) E!Value {
    if (a == .num and b == .num) switch (op) { // the usual case
        .add => return .{ .num = a.num + b.num },
        .sub => return .{ .num = a.num - b.num },
        .mul => return .{ .num = a.num * b.num },
        else => {},
    };
    switch (op) {
        .eq => return Value.of(val.compare(a, b) == .eq),
        .ne => return Value.of(val.compare(a, b) != .eq),
        .lt => return Value.of(val.compare(a, b) == .lt),
        .le => return Value.of(val.compare(a, b) != .gt),
        .gt => return Value.of(val.compare(a, b) == .gt),
        .ge => return Value.of(val.compare(a, b) != .lt),
        .add => {
            if (a == .null) return b;
            if (b == .null) return a;
            if (a.isNumber() and b.isNumber()) return .{ .num = a.float() + b.float() };
            if (a == .str and b == .str) return .{ .str = val.concat(a.str, b.str) };
            if (a == .arr and b == .arr) return .{ .arr = a.arr.plus(b.arr) };
            if (a == .obj and b == .obj) {
                var o = a.obj;
                for (0..b.obj.items().len) |i| {
                    const e = b.obj.items()[i];
                    o = o.with(e.key, e.val);
                }
                return .{ .obj = o };
            }
            return raise("{s} and {s} cannot be added", .{ about(a), about(b) });
        },
        .sub => {
            if (a.isNumber() and b.isNumber()) return .{ .num = a.float() - b.float() };
            if (a == .arr and b == .arr) {
                const r = val.array(0);
                for (0..a.arr.items().len) |i| {
                    const v = a.arr.items()[i];
                    const gone = for (0..b.arr.items().len) |k| {
                        if (val.compare(v, b.arr.items()[k]) == .eq) break true;
                    } else false;
                    if (!gone) r.push(v);
                }
                return .{ .arr = r };
            }
            return raise("{s} and {s} cannot be subtracted", .{ about(a), about(b) });
        },
        .mul => {
            if (a.isNumber() and b.isNumber()) return .{ .num = a.float() * b.float() };
            if (a == .str and b.isNumber() or b == .str and a.isNumber()) {
                const s = if (a == .str) a.str else b.str;
                const n = if (a == .str) b.float() else a.float();
                if (std.math.isNan(n) or n < 0) return .null;
                if (n * @as(f64, @floatFromInt(s.len)) >= 2147483647) return raise("Repeat string result too long", .{});
                const k: usize = @intFromFloat(n);
                const m = val.alloc(u8, k * s.len);
                for (0..k) |i| @memcpy(m[i * s.len ..][0..s.len], s);
                return .{ .str = m };
            }
            if (a == .obj and b == .obj) return .{ .obj = try merge(a.obj, b.obj) };
            return raise("{s} and {s} cannot be multiplied", .{ about(a), about(b) });
        },
        .div => {
            if (a.isNumber() and b.isNumber()) {
                if (b.float() == 0) return raise("{s} and {s} cannot be divided because the divisor is zero", .{ about(a), about(b) });
                return .{ .num = a.float() / b.float() };
            }
            if (a == .str and b == .str) return split(a.str, b.str);
            return raise("{s} and {s} cannot be divided", .{ about(a), about(b) });
        },
        .mod => {
            if (a.isNumber() and b.isNumber()) {
                const x = a.float();
                const y = b.float();
                if (std.math.isNan(x) or std.math.isNan(y)) return .{ .num = std.math.nan(f64) };
                const n = @abs(whole(y));
                if (n == 0) return raise("{s} and {s} cannot be divided (remainder) because the divisor is zero", .{ about(a), about(b) });
                const r = Value.int(@abs(whole(x)) % n);
                return if (x < 0) .{ .num = -r.num + 0 } else r;
            }
            return raise("{s} and {s} cannot be divided (remainder)", .{ about(a), about(b) });
        },
    }
}
fn merge(a: *val.Obj, b: *val.Obj) E!*val.Obj {
    if (@frameAddress() < stack_end) return raise("too much recursion", .{});
    var o = a;
    for (0..b.items().len) |i| {
        const e = b.items()[i];
        const old = o.get(e.key);
        o = o.with(e.key, if (old != null and old.? == .obj and e.val == .obj) .{ .obj = try merge(old.?.obj, e.val.obj) } else e.val);
    }
    return o;
}
fn split(s: []const u8, by: []const u8) Value {
    const r = val.array(0);
    if (s.len == 0) return .{ .arr = r };
    if (by.len == 0) {
        var i: usize = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            r.push(.{ .str = s[i..@min(s.len, i + n)] });
            i += n;
        }
    } else {
        var it = std.mem.splitSequence(u8, s, by);
        while (it.next()) |p| r.push(.{ .str = p });
    }
    return .{ .arr = r };
}

// ---------------------------------------------------------------- paths
fn range(from: Value, to: Value) Value {
    const o = val.object();
    o.put("start", from);
    o.put("end", to);
    return .{ .obj = o };
}
fn access(it: Item, key: Value) E!Item {
    if (it.p == &nowhere) return raise("Invalid path expression near attempt to access element {s} of {s}", .{ shortened(key, 29), shortened(it.v, 29) });
    return it.child(key, try index(it.v, key));
}
/// The part of `len` that a slice means.
fn bounds(key: *val.Obj, len: usize) E![2]usize {
    const from = key.get("start") orelse return raise("Array/string slice indices must be integers", .{});
    const to = key.get("end") orelse return raise("Array/string slice indices must be integers", .{});
    if (from != .null and !from.isNumber() or to != .null and !to.isNumber()) return raise("Array/string slice indices must be integers", .{});
    const n: f64 = @floatFromInt(len);
    var a = if (from == .null) 0 else from.float();
    var b = if (to == .null) n else to.float();
    if (std.math.isNan(a)) a = 0;
    if (std.math.isNan(b)) b = n;
    if (a < 0) a += n;
    if (b < 0) b += n;
    a = std.math.clamp(a, 0, n);
    b = std.math.clamp(b, a, n);
    return .{ @intFromFloat(@floor(a)), @min(len, @as(usize, @intFromFloat(@ceil(b)))) };
}
/// Bytes of the first n characters.
fn skipChars(s: []const u8, n: usize) usize {
    var i: usize = 0;
    var k = n;
    while (k > 0 and i < s.len) : (k -= 1) i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    return @min(i, s.len);
}
fn length(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| n += @intFromBool(b & 0xc0 != 0x80);
    return n;
}
fn index(v: Value, key: Value) E!Value {
    switch (v) {
        .obj => |o| if (key == .str) return o.get(key.str) orelse .null,
        .arr => |a| {
            if (key.isNumber()) {
                const f = key.float();
                if (std.math.isNan(f)) return .null;
                const n: f64 = @floatFromInt(a.items().len);
                const i = @floor(f) + if (f < 0) n else 0;
                return if (i >= 0 and i < n) a.items()[@intFromFloat(i)] else .null;
            }
            if (key == .obj) {
                const b = try bounds(key.obj, a.items().len);
                return val.arrayOf(a.items()[b[0]..b[1]]);
            }
            if (key == .arr) return occurrences(a, key.arr);
        },
        .str => |s| if (key == .obj) {
            const b = try bounds(key.obj, length(s));
            const from = skipChars(s, b[0]);
            return .{ .str = s[from..][0..skipChars(s[from..], b[1] - b[0])] };
        },
        .null => if (key == .str or key.isNumber() or key == .null) return .null else if (key == .obj) return .null,
        else => {},
    }
    if (key == .str) {
        if (key.str.len < 30) return raise("Cannot index {s} with string \"{s}\"", .{ v.kind(), key.str });
        return raise("Cannot index {s} with string", .{v.kind()});
    }
    return raise("Cannot index {s} with {s}", .{ v.kind(), key.kind() });
}
fn occurrences(a: *val.Arr, b: *val.Arr) Value {
    const r = val.array(0);
    const n = b.items().len;
    if (n == 0) return if (a.items().len == 0 or true) .{ .arr = r } else .null;
    var i: usize = 0;
    while (i + n <= a.items().len) : (i += 1) {
        const all = for (0..n) |k| {
            if (val.compare(a.items()[i + k], b.items()[k]) != .eq) break false;
        } else true;
        if (all) r.push(Value.int(i));
    }
    return .{ .arr = r };
}
fn pathValue(it: Item) E!Value {
    if (it.p == &nowhere or it.p == null) return raise("Invalid path expression with result {s}", .{shortened(it.v, 29)});
    var n: usize = 0;
    var p = it.p.?;
    while (p.up) |x| : (p = x) n += 1;
    const a = val.array(n);
    a.len = n;
    p = it.p.?;
    while (p.up) |x| : (p = x) {
        n -= 1;
        a.ptr[n] = p.key;
    }
    return .{ .arr = a };
}
fn getPath(in: Item, path: Value) E!Item {
    if (path != .arr) return raise("Path must be specified as an array", .{});
    var it = in;
    if (it.p == &nowhere) it.p = null;
    for (0..path.arr.items().len) |i| {
        const key = path.arr.items()[i];
        it = if (it.v == .null) it.child(key, .null) else it.child(key, try index(it.v, key));
    }
    if (in.p == &nowhere and path.arr.items().len > 0) return raise("Invalid path expression near attempt to access element {s} of {s}", .{ brief(path.arr.items()[0]), brief(in.v) });
    return it;
}
fn setPath(v: Value, path: *val.Arr, i: usize, new: Value) E!Value {
    if (i == path.items().len) return new;
    if (@frameAddress() < stack_end) return raise("too much recursion", .{});
    const key = path.items()[i];
    if (v == .null and key != .str and !key.isNumber() and key != .obj) return raise("Cannot index null with {s}", .{key.kind()});
    const old: Value = if (v == .null) .null else if (v == .str and key == .obj) .null else try index(v, key);
    const x = try setPath(old, path, i + 1, new);
    return put(v, key, x);
}
fn put(v: Value, key: Value, x: Value) E!Value {
    switch (key) {
        .str => |k| {
            if (v == .null) {
                const o = val.object();
                o.put(k, x);
                return .{ .obj = o };
            }
            if (v == .obj) return .{ .obj = v.obj.with(k, x) };
        },
        .num, .lit => if (v == .arr or v == .null) {
            const a = if (v == .arr) v.arr else val.array(0);
            var i = @floor(key.float());
            if (std.math.isNan(i)) i = 0;
            if (i < 0) i += @floatFromInt(a.items().len);
            if (i < 0) return raise("Out of bounds negative array index", .{});
            if (i > 536870911) return raise("Array index too large", .{});
            return .{ .arr = a.with(@intFromFloat(i), x) };
        },
        .obj => |k| {
            if (v == .str) return raise("Cannot update string slices", .{});
            if (v == .arr or v == .null) {
                if (x != .arr) return raise("A slice of an array can only be assigned another array", .{});
                const a = if (v == .arr) v.arr else val.array(0);
                const b = try bounds(k, a.items().len);
                const r = val.array(a.items().len + x.arr.items().len);
                for (0..b[0]) |i| r.push(a.items()[i]);
                for (0..x.arr.items().len) |i| r.push(x.arr.items()[i]);
                for (b[1]..a.items().len) |i| r.push(a.items()[i]);
                return .{ .arr = r };
            }
        },
        else => {},
    }
    return raise("Cannot update field at {s} index of {s}", .{ if (key == .obj) "object" else key.kind(), v.kind() });
}
fn deletePaths(v_in: Value, paths: Value) E!Value {
    if (paths != .arr) return raise("Paths must be specified as an array", .{});
    const l = val.alloc(Value, paths.arr.items().len);
    @memcpy(l, paths.arr.items());
    for (l) |p| if (p != .arr) return raise("Path must be specified as array, not {s}", .{p.kind()});
    sortValues(l);
    var v = v_in;
    var i = l.len;
    while (i > 0) { // the last ones first, so that the others stay where they are
        i -= 1;
        if (i + 1 < l.len and val.compare(l[i], l[i + 1]) == .eq) continue;
        v = try deletePath(v, l[i].arr, 0);
    }
    return v;
}
fn deletePath(v: Value, path: *val.Arr, i: usize) E!Value {
    const n = path.items().len;
    if (i == n) return .null;
    if (v == .null) return v;
    const key = path.items()[i];
    if (i + 1 < n) {
        const x = try index(v, key);
        if (x == .null) return v;
        return put(v, key, try deletePath(x, path, i + 1));
    }
    switch (v) {
        .obj => |o| {
            if (key != .str) return raise("Cannot delete {s} field of object", .{key.kind()});
            return .{ .obj = o.without(key.str) };
        },
        .arr => |a| {
            var from: usize = 0;
            var to: usize = 0;
            if (key == .obj) {
                const b = try bounds(key.obj, a.items().len);
                from = b[0];
                to = b[1];
            } else if (key.isNumber()) {
                const len: f64 = @floatFromInt(a.items().len);
                var f = @floor(key.float());
                if (f < 0) f += len;
                if (!(f >= 0 and f < len)) return v;
                from = @intFromFloat(f);
                to = from + 1;
            } else return raise("Cannot delete {s} element of array", .{key.kind()});
            const r = val.array(a.items().len);
            for (a.items(), 0..) |x, k| if (k < from or k >= to) r.push(x);
            return .{ .arr = r };
        },
        else => return raise("Cannot delete fields from {s}", .{v.kind()}),
    }
}
fn assign(to: *const Node, env: ?*const Env, in: Value, x: Value) E!Value {
    const C = struct {
        cb: Cb = .{ .f = go },
        v: *Value,
        x: Value,
        fn go(p: *const Cb, it: Item) E!void {
            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
            const path = try pathValue(it);
            self.v.* = try setPath(self.v.*, path.arr, 0, self.x);
        }
    };
    var v = in;
    const k = C{ .v = &v, .x = x };
    try each(to, env, .{ .v = in, .p = &root }, &k.cb);
    return v;
}
const Change = struct {
    f: ?*const Node = null,
    env: ?*const Env = null,
    arith: bool = false,
    op: ?lang.Op = null, // of `op=`; null: //=
    right: Value = .null,

    fn apply(self: Change, old: Value) E!?Value {
        if (self.arith) return if (self.op) |op| try binary(op, old, self.right) else if (old.truthy()) old else self.right;
        const f = self.f.?;
        if (f.single) return try value(f, self.env, old);
        const C = struct {
            cb: Cb = .{ .f = go },
            v: *?Value,
            fn go(p: *const Cb, it: Item) E!void {
                const s: *const @This() = @alignCast(@fieldParentPtr("cb", p));
                s.v.* = it.v;
            }
        };
        var v: ?Value = null;
        const k = C{ .v = &v };
        try limited(f, self.env, .{ .v = old }, 1, &k.cb);
        return v;
    }
};
fn modify(to: *const Node, env: ?*const Env, in: Value, how: Change) E!Value {
    const C = struct {
        cb: Cb = .{ .f = go },
        v: *Value,
        gone: *val.Arr,
        how: *const Change,
        fn go(p: *const Cb, it: Item) E!void {
            const self: *const @This() = @alignCast(@fieldParentPtr("cb", p));
            const path = try pathValue(it);
            const old = (try getPath(.{ .v = self.v.* }, path)).v;
            if (try self.how.apply(old)) |new| self.v.* = try setPath(self.v.*, path.arr, 0, new) else self.gone.push(path);
        }
    };
    var v = in;
    const gone = val.array(0);
    const k = C{ .v = &v, .gone = gone, .how = &how };
    try each(to, env, .{ .v = in, .p = &root }, &k.cb);
    return if (gone.len > 0) deletePaths(v, .{ .arr = gone }) else v;
}
fn sortValues(l: []Value) void {
    u.sort(Value, l, {}, struct {
        fn less(_: void, a: Value, b: Value) bool {
            return val.compare(a, b) == .lt;
        }
    }.less);
}

// ---------------------------------------------------------------- functions
const Native = struct { name: []const u8, args: usize, f: *const fn (Value, []const Value) E!Value };
const Args = []const Value;
fn numeric(v: Value) E!f64 {
    if (!v.isNumber()) return raise("{s} number required", .{about(v)});
    return v.float();
}
fn math1(comptime name: []const u8) Native {
    return .{ .name = name, .args = 0, .f = struct {
        fn f(in: Value, _: Args) E!Value {
            const even = x87.needed and (same(name, "rint") or same(name, "nearbyint"));
            return .{ .num = if (even) x87.rint(try numeric(in)) else @field(c, name)(try numeric(in)) };
        }
    }.f };
}
const x87 = @import("x87.zig");
fn math2(comptime name: []const u8) Native {
    return .{ .name = name, .args = 2, .f = struct {
        fn f(_: Value, a: Args) E!Value {
            return .{ .num = @field(c, name)(try numeric(a[0]), try numeric(a[1])) };
        }
    }.f };
}
const natives = blk: {
    var l: []const Native = &.{
        .{ .name = "length", .args = 0, .f = fLength },
        .{ .name = "utf8bytelength", .args = 0, .f = fBytes },
        .{ .name = "not", .args = 0, .f = fNot },
        .{ .name = "type", .args = 0, .f = fType },
        .{ .name = "keys", .args = 0, .f = fKeys },
        .{ .name = "keys_unsorted", .args = 0, .f = fKeysUnsorted },
        .{ .name = "has", .args = 1, .f = fHas },
        .{ .name = "contains", .args = 1, .f = fContains },
        .{ .name = "tostring", .args = 0, .f = fToString },
        .{ .name = "tojson", .args = 0, .f = fToJson },
        .{ .name = "fromjson", .args = 0, .f = fFromJson },
        .{ .name = "tonumber", .args = 0, .f = fToNumber },
        .{ .name = "toboolean", .args = 0, .f = fToBoolean },
        .{ .name = "ascii_downcase", .args = 0, .f = fDown },
        .{ .name = "ascii_upcase", .args = 0, .f = fUp },
        .{ .name = "explode", .args = 0, .f = fExplode },
        .{ .name = "implode", .args = 0, .f = fImplode },
        .{ .name = "split", .args = 1, .f = fSplit },
        .{ .name = "startswith", .args = 1, .f = fStarts },
        .{ .name = "endswith", .args = 1, .f = fEnds },
        .{ .name = "trim", .args = 0, .f = fTrim },
        .{ .name = "ltrim", .args = 0, .f = fLtrim },
        .{ .name = "rtrim", .args = 0, .f = fRtrim },
        .{ .name = "indices", .args = 1, .f = fIndices },
        .{ .name = "sort", .args = 0, .f = fSort },
        .{ .name = "unique", .args = 0, .f = fUnique },
        .{ .name = "min", .args = 0, .f = fMin },
        .{ .name = "max", .args = 0, .f = fMax },
        .{ .name = "bsearch", .args = 1, .f = fBsearch },
        .{ .name = "setpath", .args = 2, .f = fSetPath },
        .{ .name = "delpaths", .args = 1, .f = fDelPaths },
        .{ .name = "format", .args = 1, .f = fFormat },
        .{ .name = "env", .args = 0, .f = fEnv },
        .{ .name = "halt_error", .args = 1, .f = fHaltError },
        .{ .name = "stderr", .args = 0, .f = fStderr },
        .{ .name = "input_filename", .args = 0, .f = fFilename },
        .{ .name = "get_search_list", .args = 0, .f = fSearch },
        .{ .name = "modulemeta", .args = 0, .f = fModule },
        .{ .name = "have_literal_numbers", .args = 0, .f = fTrue },
        .{ .name = "have_decnum", .args = 0, .f = fTrue },
        .{ .name = "infinite", .args = 0, .f = fInfinite },
        .{ .name = "nan", .args = 0, .f = fNan },
        .{ .name = "isinfinite", .args = 0, .f = fIsInfinite },
        .{ .name = "isnan", .args = 0, .f = fIsNan },
        .{ .name = "isnormal", .args = 0, .f = fIsNormal },
        .{ .name = "abs", .args = 0, .f = fAbs },
        .{ .name = "frexp", .args = 0, .f = fFrexp },
        .{ .name = "modf", .args = 0, .f = fModf },
        .{ .name = "lgamma_r", .args = 0, .f = fLgammaR },
        .{ .name = "gamma", .args = 0, .f = fGamma },
        .{ .name = "significand", .args = 0, .f = fSignificand },
        .{ .name = "exp10", .args = 0, .f = fExp10 },
        .{ .name = "drem", .args = 2, .f = fDrem },
        .{ .name = "ldexp", .args = 2, .f = fLdexp },
        .{ .name = "scalb", .args = 2, .f = fLdexp },
        .{ .name = "scalbln", .args = 2, .f = fLdexp },
        .{ .name = "jn", .args = 2, .f = fJn },
        .{ .name = "yn", .args = 2, .f = fYn },
        .{ .name = "nexttoward", .args = 2, .f = fNextToward },
        .{ .name = "fma", .args = 3, .f = fFma },
        .{ .name = "now", .args = 0, .f = fNow },
        .{ .name = "mktime", .args = 0, .f = fMktime },
        .{ .name = "gmtime", .args = 0, .f = fGmtime },
        .{ .name = "localtime", .args = 0, .f = fLocaltime },
        .{ .name = "strftime", .args = 1, .f = fStrftime },
        .{ .name = "strflocaltime", .args = 1, .f = fStrflocaltime },
        .{ .name = "strptime", .args = 1, .f = fStrptime },
        .{ .name = "test", .args = 2, .f = fTest },
        .{ .name = "_match", .args = 2, .f = fMatch },
        .{ .name = "_re", .args = 1, .f = fRe },
        .{ .name = "_captures", .args = 0, .f = fCaptures },
        .{ .name = "_pieces", .args = 1, .f = fPieces },
        .{ .name = "_join", .args = 2, .f = fJoin },
        .{ .name = "_flatten", .args = 1, .f = fFlatten },
        .{ .name = "_sort_by", .args = 1, .f = fSortBy },
        .{ .name = "_group_by", .args = 1, .f = fGroupBy },
        .{ .name = "_unique_by", .args = 1, .f = fUniqueBy },
        .{ .name = "_min_by", .args = 1, .f = fMinBy },
        .{ .name = "_max_by", .args = 1, .f = fMaxBy },
    };
    for ([_][]const u8{ "floor", "ceil", "sqrt", "round", "trunc", "rint", "nearbyint", "fabs", "sin", "cos", "tan", "asin", "acos", "atan", "sinh", "cosh", "tanh", "asinh", "acosh", "atanh", "exp", "exp2", "expm1", "log", "log2", "log10", "log1p", "logb", "cbrt", "lgamma", "tgamma", "erf", "erfc", "j0", "j1", "y0", "y1" }) |n| l = l ++ [_]Native{math1(n)};
    for ([_][]const u8{ "pow", "atan2", "fmod", "fmin", "fmax", "fdim", "hypot", "copysign", "nextafter", "remainder" }) |n| l = l ++ [_]Native{math2(n)};
    break :blk l;
};
fn findNative(name: []const u8, args: usize) ?usize {
    for (natives, 0..) |f, i| if (f.args == args and same(f.name, name)) return i;
    return null;
}
fn fLength(in: Value, _: Args) E!Value {
    return switch (in) {
        .null => Value.int(0),
        .str => |s| Value.int(length(s)),
        .arr => |a| Value.int(a.items().len),
        .obj => |o| Value.int(o.items().len),
        .num => |n| .{ .num = @abs(n) },
        .lit => |t| if (t[0] == '-') val.negated(in) else in,
        else => raise("{s} has no length", .{about(in)}),
    };
}
fn fBytes(in: Value, _: Args) E!Value {
    if (in != .str) return raise("{s} only strings have UTF-8 byte length", .{about(in)});
    return Value.int(in.str.len);
}
fn fNot(in: Value, _: Args) E!Value {
    return Value.of(!in.truthy());
}
fn fTrue(_: Value, _: Args) E!Value {
    return .true;
}
fn fType(in: Value, _: Args) E!Value {
    return .{ .str = in.kind() };
}
fn fKeys(in: Value, a: Args) E!Value {
    if (in != .obj) return fKeysUnsorted(in, a);
    const l = in.obj.sorted();
    const r = val.array(l.len);
    for (l) |e| r.push(.{ .str = e.key });
    return .{ .arr = r };
}
fn fKeysUnsorted(in: Value, _: Args) E!Value {
    const r = val.array(0);
    switch (in) {
        .obj => |o| for (o.items()) |e| r.push(.{ .str = e.key }),
        .arr => |a| for (0..a.items().len) |i| r.push(Value.int(i)),
        else => return raise("{s} has no keys", .{about(in)}),
    }
    return .{ .arr = r };
}
fn fHas(in: Value, a: Args) E!Value {
    if (in == .obj and a[0] == .str) return Value.of(in.obj.get(a[0].str) != null);
    if (in == .arr and a[0].isNumber()) {
        const f = a[0].float();
        return Value.of(f >= 0 and f < @as(f64, @floatFromInt(in.arr.items().len)));
    }
    return raise("Cannot check whether {s} has a {s} key", .{ in.kind(), a[0].kind() });
}
fn contains(a: Value, b: Value) E!bool {
    if (@frameAddress() < stack_end) return raise("too much recursion", .{});
    if (a == .obj and b == .obj) {
        for (0..b.obj.items().len) |i| {
            const e = b.obj.items()[i];
            const x = a.obj.get(e.key) orelse return false;
            if (!try containsIn(x, e.val)) return false;
        }
        return true;
    }
    if (a == .arr and b == .arr) {
        for (0..b.arr.items().len) |i| {
            const found = for (0..a.arr.items().len) |k| {
                if (try containsIn(a.arr.items()[k], b.arr.items()[i])) break true;
            } else false;
            if (!found) return false;
        }
        return true;
    }
    if (a == .str and b == .str) return std.mem.indexOf(u8, a.str, b.str) != null;
    return val.compare(a, b) == .eq;
}
fn containsIn(a: Value, b: Value) E!bool {
    return if (same(a.kind(), b.kind())) contains(a, b) else false;
}
fn fContains(in: Value, a: Args) E!Value {
    if (!same(in.kind(), a[0].kind())) return raise("{s} and {s} cannot have their containment checked", .{ about(in), about(a[0]) });
    return Value.of(try contains(in, a[0]));
}
fn text(v: Value) []const u8 {
    return if (v == .str) v.str else val.json(v);
}
fn fToString(in: Value, _: Args) E!Value {
    return .{ .str = text(in) };
}
fn fToJson(in: Value, _: Args) E!Value {
    return .{ .str = val.json(in) };
}
fn fFromJson(in: Value, _: Args) E!Value {
    if (in != .str) return raise("{s} only strings can be parsed", .{about(in)});
    var p = val.Parser.init();
    defer p.deinit();
    var pos: usize = 0;
    var got: ?Value = null;
    while (true) switch (p.feed(in.str, &pos)) {
        .value => |v| {
            if (got != null) return raise("Unexpected extra JSON values (while parsing '{s}')", .{in.str});
            got = v;
        },
        .more => break,
        .broken => return raise("{s} at line {d}, column {d} (while parsing '{s}')", .{ p.problem, p.line, p.column, in.str }),
    };
    if (p.end() catch return raise("{s} at EOF at line {d}, column {d} (while parsing '{s}')", .{ p.problem, p.line, p.column, in.str })) |v| {
        if (got != null) return raise("Unexpected extra JSON values (while parsing '{s}')", .{in.str});
        got = v;
    }
    return got orelse raise("Expected JSON value (while parsing '{s}')", .{in.str});
}
fn fToNumber(in: Value, _: Args) E!Value {
    if (in.isNumber()) return in;
    if (in == .str) {
        if (val.number(in.str)) |v| return v;
        if (in.str.len > 0) if (val.Parser.special(in.str)) |v| return v;
    }
    return raise("{s} cannot be parsed as a number", .{about(in)});
}
fn fToBoolean(in: Value, _: Args) E!Value {
    if (in == .true or in == .false) return in;
    if (in == .str and same(in.str, "true")) return .true;
    if (in == .str and same(in.str, "false")) return .false;
    return raise("{s} cannot be parsed as a boolean", .{about(in)});
}
fn cased(in: Value, comptime f: fn (u8) u8) E!Value {
    if (in != .str) return raise("explode input must be a string", .{});
    const m = val.alloc(u8, in.str.len);
    for (in.str, m) |a, *b| b.* = f(a);
    return .{ .str = m };
}
fn fDown(in: Value, _: Args) E!Value {
    return cased(in, std.ascii.toLower);
}
fn fUp(in: Value, _: Args) E!Value {
    return cased(in, std.ascii.toUpper);
}
fn fExplode(in: Value, _: Args) E!Value {
    if (in != .str) return raise("explode input must be a string", .{});
    const r = val.array(in.str.len);
    var it = std.unicode.Utf8View.initUnchecked(in.str).iterator();
    while (it.nextCodepoint()) |p| r.push(Value.int(p));
    return .{ .arr = r };
}
fn fImplode(in: Value, _: Args) E!Value {
    if (in != .arr) return raise("implode input must be an array", .{});
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    for (in.arr.items()) |v| {
        if (!v.isNumber()) return raise("{s} can't be imploded, unicode codepoint needs to be numeric", .{about(v)});
        const f = v.float();
        const p: u21 = if (f >= 0 and f < 0x110000 and !(f >= 0xd800 and f < 0xe000)) @intFromFloat(f) else 0xfffd;
        var b: [4]u8 = undefined;
        o.pushSlice(b[0 .. std.unicode.utf8Encode(p, &b) catch 0]);
    }
    return val.string(o.items);
}
fn fSplit(in: Value, a: Args) E!Value {
    if (in != .str or a[0] != .str) return raise("split input and separator must be strings", .{});
    return split(in.str, a[0].str);
}
fn fStarts(in: Value, a: Args) E!Value {
    if (in != .str or a[0] != .str) return raise("startswith() requires string inputs", .{});
    return Value.of(std.mem.startsWith(u8, in.str, a[0].str));
}
fn fEnds(in: Value, a: Args) E!Value {
    if (in != .str or a[0] != .str) return raise("endswith() requires string inputs", .{});
    return Value.of(std.mem.endsWith(u8, in.str, a[0].str));
}
fn trimmed(in: Value, left: bool, right: bool) E!Value {
    if (in != .str) return raise("trim input must be a string", .{});
    var s = in.str;
    const spaces = [_][]const u8{ "\t", "\n", "\x0b", "\x0c", "\r", " ", "\u{85}", "\u{a0}", "\u{1680}", "\u{2000}", "\u{2001}", "\u{2002}", "\u{2003}", "\u{2004}", "\u{2005}", "\u{2006}", "\u{2007}", "\u{2008}", "\u{2009}", "\u{200a}", "\u{2028}", "\u{2029}", "\u{202f}", "\u{205f}", "\u{3000}" };
    if (left) again: while (true) {
        for (spaces) |w| if (std.mem.startsWith(u8, s, w)) {
            s = s[w.len..];
            continue :again;
        };
        break;
    };
    if (right) again: while (true) {
        for (spaces) |w| if (std.mem.endsWith(u8, s, w)) {
            s.len -= w.len;
            continue :again;
        };
        break;
    };
    return .{ .str = s };
}
fn fTrim(in: Value, _: Args) E!Value {
    return trimmed(in, true, true);
}
fn fLtrim(in: Value, _: Args) E!Value {
    return trimmed(in, true, false);
}
fn fRtrim(in: Value, _: Args) E!Value {
    return trimmed(in, false, true);
}
fn fIndices(in: Value, a: Args) E!Value {
    if (in == .arr) return if (a[0] == .arr) occurrences(in.arr, a[0].arr) else occurrences(in.arr, val.arrayOf(a).arr);
    if (in == .str and a[0] == .str) {
        const r = val.array(0);
        if (a[0].str.len == 0) return .{ .arr = r };
        var i: usize = 0;
        var chars: usize = 0;
        var last: usize = 0;
        while (std.mem.indexOfPos(u8, in.str, i, a[0].str)) |k| {
            chars += length(in.str[last..k]);
            last = k;
            r.push(Value.int(chars));
            i = k + 1;
        }
        return .{ .arr = r };
    }
    return index(in, a[0]);
}
fn needArray(in: Value) E!*val.Arr {
    if (in != .arr) return raise("{s} cannot be sorted, as it is not an array", .{about(in)});
    return in.arr;
}
fn fSort(in: Value, _: Args) E!Value {
    const a = val.arrayOf((try needArray(in)).items());
    sortValues(a.arr.items());
    return a;
}
fn fMin(in: Value, _: Args) E!Value {
    return extreme(in, in, false);
}
fn fMax(in: Value, _: Args) E!Value {
    return extreme(in, in, true);
}
fn fMinBy(in: Value, a: Args) E!Value {
    return extreme(in, a[0], false);
}
fn fMaxBy(in: Value, a: Args) E!Value {
    return extreme(in, a[0], true);
}
fn extreme(in: Value, keys: Value, max: bool) E!Value {
    if (in != .arr or keys != .arr) return raise("{s} and {s} cannot be iterated over", .{ about(in), about(keys) });
    if (in.arr.items().len == 0) return .null;
    var best: usize = 0;
    for (1..in.arr.items().len) |i| {
        const less = val.compare(keys.arr.items()[i], keys.arr.items()[best]) == .lt;
        if (less != max) best = i;
    }
    return in.arr.items()[best];
}
const Keyed = struct { key: Value, v: Value, i: usize };
fn keyed(in: Value, keys: Value) E![]Keyed {
    if (in != .arr or keys != .arr or in.arr.items().len != keys.arr.items().len) return raise("{s} and {s} cannot be sorted, as they are not both arrays", .{ about(in), about(keys) });
    const l = val.alloc(Keyed, in.arr.items().len);
    for (l, 0..) |*k, i| k.* = .{ .key = keys.arr.items()[i], .v = in.arr.items()[i], .i = i };
    u.sort(Keyed, l, {}, struct {
        fn less(_: void, a: Keyed, b: Keyed) bool {
            const r = val.compare(a.key, b.key);
            return r == .lt or r == .eq and a.i < b.i;
        }
    }.less);
    return l;
}
fn fSortBy(in: Value, a: Args) E!Value {
    const r = val.array(0);
    for (try keyed(in, a[0])) |k| r.push(k.v);
    return .{ .arr = r };
}
fn fGroupBy(in: Value, a: Args) E!Value {
    const r = val.array(0);
    var last: Value = .null;
    var group: ?*val.Arr = null;
    for (try keyed(in, a[0])) |k| {
        if (group == null or val.compare(last, k.key) != .eq) {
            group = val.array(0);
            r.push(.{ .arr = group.? });
            last = k.key;
        }
        group.?.push(k.v);
    }
    return .{ .arr = r };
}
fn fUnique(in: Value, _: Args) E!Value {
    return fUniqueBy(.{ .arr = try needArray(in) }, &.{in});
}
fn fUniqueBy(in: Value, a: Args) E!Value {
    const r = val.array(0);
    var last: ?Value = null;
    for (try keyed(in, a[0])) |k| {
        if (last == null or val.compare(last.?, k.key) != .eq) r.push(k.v);
        last = k.key;
    }
    return .{ .arr = r };
}
fn fBsearch(in: Value, a: Args) E!Value {
    if (in != .arr) return raise("{s} cannot be searched from", .{about(in)});
    var lo: usize = 0;
    var hi = in.arr.items().len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (val.compare(in.arr.items()[mid], a[0])) {
            .eq => return Value.int(mid),
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return Value.int(-1 - @as(i64, @intCast(lo)));
}
fn fSetPath(in: Value, a: Args) E!Value {
    if (a[0] != .arr) return raise("Path must be specified as an array", .{});
    return setPath(in, a[0].arr, 0, a[1]);
}
fn fDelPaths(in: Value, a: Args) E!Value {
    return deletePaths(in, a[0]);
}
fn flatten(o: *val.Arr, v: Value, depth: f64) E!void {
    if (@frameAddress() < stack_end) return raise("too much recursion", .{});
    const n = if (v == .arr) v.arr.items().len else v.obj.items().len;
    for (0..n) |i| {
        const x = if (v == .arr) v.arr.items()[i] else v.obj.items()[i].val;
        if (x == .arr and depth != 0) try flatten(o, x, depth - 1) else o.push(x);
    }
}
fn fFlatten(in: Value, a: Args) E!Value {
    if (in != .arr and in != .obj) return raise("Cannot iterate over {s}", .{about(in)});
    if (!a[0].isNumber()) return raise("{s} and number (1) cannot be subtracted", .{about(a[0])});
    const r = val.array(0);
    try flatten(r, in, a[0].float());
    return .{ .arr = r };
}
var environment: ?Value = null;
fn fEnv(_: Value, _: Args) E!Value {
    if (environment == null) {
        val.permanent = true;
        const o = val.object();
        for (std.mem.span(std.c.environ)) |e| {
            const s = std.mem.span(e orelse continue);
            const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
            o.put(val.valid(s[0..eq]), .{ .str = val.valid(s[eq + 1 ..]) });
        }
        val.permanent = false;
        environment = .{ .obj = o };
    }
    return environment.?;
}
var exit_code: u8 = 0;
fn fHaltError(in: Value, a: Args) E!Value {
    if (!a[0].isNumber()) return raise("{s} halt_error/1: number required", .{about(in)});
    u.flush();
    if (in == .str) u.err(in.str) else if (in != .null) {
        u.err(val.json(in));
        u.err("\n");
    }
    exit_code = @truncate(@as(u64, @bitCast(whole(a[0].float()))));
    return error.Halt;
}
fn fStderr(in: Value, _: Args) E!Value {
    u.flush();
    u.err(val.json(in));
    return in;
}
fn fFilename(_: Value, _: Args) E!Value {
    return if (input.name) |n| .{ .str = n } else .null;
}
fn fSearch(_: Value, _: Args) E!Value {
    const r = val.array(4);
    for (lang.search) |s| r.push(.{ .str = s });
    return .{ .arr = r };
}
fn fModule(in: Value, _: Args) E!Value {
    if (in != .str) return raise("modulemeta input module name must be a string", .{});
    return lang.metadata(in.str) orelse raise("module not found: {s}", .{in.str});
}
fn fInfinite(_: Value, _: Args) E!Value {
    return .{ .num = std.math.inf(f64) };
}
fn fNan(_: Value, _: Args) E!Value {
    return .{ .num = std.math.nan(f64) };
}
fn fIsInfinite(in: Value, _: Args) E!Value {
    return Value.of(in.isNumber() and std.math.isInf(in.float()));
}
fn fIsNan(in: Value, _: Args) E!Value {
    return Value.of(in.isNumber() and std.math.isNan(in.float()));
}
fn fIsNormal(in: Value, _: Args) E!Value {
    return Value.of(in.isNumber() and std.math.isNormal(in.float()));
}
fn fAbs(in: Value, _: Args) E!Value {
    if (!in.isNumber()) return raise("{s} cannot be negated", .{about(in)});
    if (in == .num) return .{ .num = @abs(in.num) };
    return if (in.lit[0] == '-') val.negated(in) else in;
}
fn fFrexp(in: Value, _: Args) E!Value {
    const x = try numeric(in);
    var e: c_int = 0;
    const m = c.frexp(x, &e);
    return val.arrayOf(&.{ .{ .num = m }, Value.int(if (std.math.isFinite(x)) e else 0) });
}
fn fModf(in: Value, _: Args) E!Value {
    var i: f64 = 0;
    const f = c.modf(try numeric(in), &i);
    return val.arrayOf(&.{ .{ .num = f }, .{ .num = i } });
}
/// The sign of gamma(x).
fn gammaSign(x: f64) f64 {
    if (std.math.isNan(x)) return 1;
    if (x < 0 and @floor(x) != x) return if (@mod(@floor(x), 2) != 0) -1 else 1;
    return if (x == 0 and std.math.signbit(x)) -1 else 1;
}
fn fLgammaR(in: Value, _: Args) E!Value {
    const x = try numeric(in);
    return val.arrayOf(&.{ .{ .num = c.lgamma(x) }, .{ .num = gammaSign(x) } });
}
fn fGamma(in: Value, _: Args) E!Value {
    return .{ .num = c.lgamma(try numeric(in)) };
}
fn fSignificand(in: Value, _: Args) E!Value {
    const x = try numeric(in);
    if (x == 0 or !std.math.isFinite(x)) return .{ .num = x };
    return .{ .num = c.scalbn(x, -c.ilogb(x)) };
}
fn fExp10(in: Value, _: Args) E!Value {
    return .{ .num = c.pow(10, try numeric(in)) };
}
fn fDrem(_: Value, a: Args) E!Value {
    return .{ .num = c.remainder(try numeric(a[0]), try numeric(a[1])) };
}
fn small(x: f64) c_int {
    return @intFromFloat(std.math.clamp(if (std.math.isNan(x)) 0 else x, -1_000_000, 1_000_000));
}
fn fLdexp(_: Value, a: Args) E!Value {
    return .{ .num = c.ldexp(try numeric(a[0]), small(try numeric(a[1]))) };
}
fn fJn(_: Value, a: Args) E!Value {
    return .{ .num = c.jn(small(try numeric(a[0])), try numeric(a[1])) };
}
fn fYn(_: Value, a: Args) E!Value {
    return .{ .num = c.yn(small(try numeric(a[0])), try numeric(a[1])) };
}
fn fNextToward(_: Value, a: Args) E!Value {
    return .{ .num = c.nextafter(try numeric(a[0]), try numeric(a[1])) };
}
fn fFma(_: Value, a: Args) E!Value {
    return .{ .num = c.fma(try numeric(a[0]), try numeric(a[1]), try numeric(a[2])) };
}

// ---- @formats
const formats = [_][]const u8{ "text", "json", "csv", "tsv", "html", "uri", "urid", "sh", "base64", "base64d", "base32", "base32d" };
fn isFormat(name: []const u8) bool {
    return for (formats) |f| {
        if (same(f, name)) break true;
    } else false;
}
fn fFormat(in: Value, a: Args) E!Value {
    if (a[0] != .str) return raise("{s} is not a valid format", .{about(a[0])});
    return .{ .str = try format(a[0].str, in) };
}
fn format(f: []const u8, in: Value) E![]const u8 {
    if (same(f, "text")) return text(in);
    if (same(f, "json")) return val.json(in);
    var o = u.Vec(u8).init(u.alloc);
    defer o.deinit();
    if (same(f, "csv") or same(f, "tsv")) {
        const csv = f[0] == 'c';
        if (in != .arr) return raise("{s} cannot be {s}-formatted, only array", .{ about(in), f });
        for (in.arr.items(), 0..) |v, i| {
            if (i > 0) o.push(if (csv) ',' else '\t');
            switch (v) {
                .null => {},
                .false, .true, .lit => o.pushSlice(val.json(v)),
                .num => |n| if (!std.math.isNan(n)) o.pushSlice(val.json(v)),
                .str => |s| if (csv) {
                    o.push('"');
                    for (s) |b| {
                        if (b == '"') o.push('"');
                        o.push(b);
                    }
                    o.push('"');
                } else for (s) |b| switch (b) {
                    '\t' => o.pushSlice("\\t"),
                    '\n' => o.pushSlice("\\n"),
                    '\r' => o.pushSlice("\\r"),
                    '\\' => o.pushSlice("\\\\"),
                    else => o.push(b),
                },
                else => return raise("{s} is not valid in a csv row", .{about(v)}),
            }
        }
    } else if (same(f, "html")) {
        for (text(in)) |b| switch (b) {
            '<' => o.pushSlice("&lt;"),
            '>' => o.pushSlice("&gt;"),
            '&' => o.pushSlice("&amp;"),
            '\'' => o.pushSlice("&apos;"),
            '"' => o.pushSlice("&quot;"),
            else => o.push(b),
        };
    } else if (same(f, "uri")) {
        for (text(in)) |b| {
            if (std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "-_.~", b) != null) o.push(b) else {
                var t: [3]u8 = undefined;
                o.pushSlice(u.bufPrint(&t, "%{X:0>2}", .{b}) catch "");
            }
        }
    } else if (same(f, "urid")) {
        const s = text(in);
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] != '%') {
                o.push(s[i]);
                continue;
            }
            const x = if (i + 3 <= s.len) std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16) catch null else null;
            o.push(x orelse return raise("{s} is not a valid uri encoding", .{about(.{ .str = s })}));
            i += 2;
        }
        return val.dupe(val.valid(o.items));
    } else if (same(f, "sh")) {
        const list = if (in == .arr) in.arr.items() else &[_]Value{in};
        for (list, 0..) |v, i| {
            if (i > 0) o.push(' ');
            switch (v) {
                .str => |s| {
                    o.push('\'');
                    for (s) |b| if (b == '\'') o.pushSlice("'\\''") else o.push(b);
                    o.push('\'');
                },
                .arr, .obj => return raise("{s} can not be escaped for shell", .{about(v)}),
                else => o.pushSlice(val.json(v)),
            }
        }
    } else if (same(f, "base64")) {
        const s = text(in);
        const enc = std.base64.standard.Encoder;
        return enc.encode(val.alloc(u8, enc.calcSize(s.len)), s);
    } else if (same(f, "base64d")) {
        const s = text(in);
        var bits: u32 = 0;
        var n: u32 = 0;
        var used: usize = 0;
        for (s) |b| {
            if (b == '=') break;
            const k = std.mem.indexOfScalar(u8, &std.base64.standard_alphabet_chars, b) orelse return raise("{s} is not valid base64 data", .{about(.{ .str = s })});
            used += 1;
            bits = bits << 6 | @as(u32, @intCast(k));
            n += 6;
            if (n >= 8) {
                n -= 8;
                o.push(@truncate(bits >> @intCast(n)));
            }
        }
        if (used % 4 == 1) return raise("{s} trailing base64 byte found", .{about(.{ .str = s })});
        return val.dupe(val.valid(o.items));
    } else if (same(f, "base32")) {
        const s = text(in);
        var i: usize = 0;
        while (i < s.len) : (i += 5) {
            var x: u64 = 0;
            for (0..5) |k| x = x << 8 | if (i + k < s.len) s[i + k] else 0;
            const left: usize = @min(5, s.len - i);
            const chars = (left * 8 + 4) / 5;
            for (0..8) |k| o.push(if (k < chars) "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"[@intCast(x >> @intCast(35 - 5 * k) & 31)] else '=');
        }
    } else if (same(f, "base32d")) {
        const s = text(in);
        var bits: u32 = 0;
        var n: u32 = 0;
        for (s) |b| {
            if (b == '=') continue;
            const k = std.mem.indexOfScalar(u8, "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567", b) orelse return raise("{s} is not valid base32 data", .{about(.{ .str = s })});
            bits = bits << 5 | @as(u32, @intCast(k));
            n += 5;
            if (n >= 8) {
                n -= 8;
                o.push(@truncate(bits >> @intCast(n)));
            }
        }
        return val.dupe(val.valid(o.items));
    } else return raise("{s} is not a valid format", .{f});
    return val.dupe(o.items);
}

// ---- time
fn fNow(_: Value, _: Args) E!Value {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return .{ .num = @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9 };
}
fn broken(tm: *const c.struct_tm, seconds: f64) Value {
    return val.arrayOf(&.{ Value.int(@as(i64, tm.tm_year) + 1900), Value.int(tm.tm_mon), Value.int(tm.tm_mday), Value.int(tm.tm_hour), Value.int(tm.tm_min), .{ .num = @as(f64, @floatFromInt(tm.tm_sec)) + (seconds - @floor(seconds)) }, Value.int(tm.tm_wday), Value.int(tm.tm_yday) });
}
fn toTime(in: Value, comptime local: bool) E!Value {
    const what = if (local) "localtime()" else "gmtime()";
    if (!in.isNumber()) return raise(what ++ " requires numeric inputs", .{});
    const f = in.float();
    if (!(@abs(f) < 6e16)) return raise("error converting number of seconds since epoch to datetime", .{});
    var t: c.time_t = @intFromFloat(@floor(f));
    var tm: c.struct_tm = undefined;
    if ((if (local) c.localtime_r(&t, &tm) else c.gmtime_r(&t, &tm)) == null) return raise("error converting number of seconds since epoch to datetime", .{});
    return broken(&tm, f);
}
fn fGmtime(in: Value, _: Args) E!Value {
    return toTime(in, false);
}
fn fLocaltime(in: Value, _: Args) E!Value {
    return toTime(in, true);
}
fn fromTime(in: Value, comptime who: []const u8) E!c.struct_tm {
    if (in != .arr) return raise(who ++ " requires array inputs", .{});
    var tm = std.mem.zeroes(c.struct_tm);
    tm.tm_mday = 0;
    const fields = [_][]const u8{ "tm_year", "tm_mon", "tm_mday", "tm_hour", "tm_min", "tm_sec", "tm_wday", "tm_yday" };
    inline for (fields, 0..) |name, i| if (i < in.arr.items().len) {
        const v = in.arr.items()[i];
        if (!v.isNumber()) return raise(who ++ " requires parsed datetime inputs", .{});
        const x = v.float() - if (i == 0) @as(f64, 1900) else 0;
        @field(tm, name) = @intFromFloat(std.math.clamp(if (std.math.isNan(x)) 0 else @trunc(x), -2147483648, 2147483647));
    };
    return tm;
}
fn fMktime(in: Value, _: Args) E!Value {
    var tm = try fromTime(in, "mktime");
    return Value.int(c.timegm(&tm));
}
fn timeText(tm_in: c.struct_tm, fmt: []const u8, local: bool) E!Value {
    var tm = tm_in;
    if (fmt.len == 0) return .{ .str = "" };
    // the zone is ours to say
    var f = u.Vec(u8).init(u.alloc);
    defer f.deinit();
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] == '%' and i + 1 < fmt.len) {
            i += 1;
            if (!local and fmt[i] == 'Z') f.pushSlice("GMT") else if (!local and fmt[i] == 'z') f.pushSlice("+0000") else if (tm.tm_year > 8099 and (fmt[i] == 'Y' or fmt[i] == 'F')) {
                var b: [40]u8 = undefined;
                f.pushSlice(u.bufPrint(&b, "{d}{s}", .{ @as(i64, tm.tm_year) + 1900, @as([]const u8, if (fmt[i] == 'F') "-%m-%d" else "") }) catch "");
            } else {
                f.push('%');
                f.push(fmt[i]);
            }
        } else f.push(fmt[i]);
    }
    f.push(0);
    const buf = val.alloc(u8, 4096 + fmt.len * 4);
    const n = c.strftime(buf.ptr, buf.len, f.items.ptr, &tm);
    if (n == 0) return raise("{s}/1: unknown system failure", .{@as([]const u8, if (local) "strflocaltime" else "strftime")});
    return .{ .str = val.valid(buf[0..n]) };
}
fn fStrftime(in: Value, a: Args) E!Value {
    const t = if (in.isNumber()) try toTime(in, false) else in;
    if (t != .arr) return raise("strftime/1 requires parsed datetime inputs", .{});
    if (a[0] != .str) return raise("strftime/1 requires a string format", .{});
    var tm = try fromTime(t, "strftime/1");
    _ = c.timegm(&tm);
    return timeText(tm, a[0].str, false);
}
fn fStrflocaltime(in: Value, a: Args) E!Value {
    const t = if (in.isNumber()) try toTime(in, true) else in;
    if (t != .arr) return raise("strflocaltime/1 requires parsed datetime inputs", .{});
    if (a[0] != .str) return raise("strflocaltime/1 requires a string format", .{});
    var tm = try fromTime(t, "strflocaltime/1");
    tm.tm_isdst = -1;
    _ = c.mktime(&tm);
    return timeText(tm, a[0].str, true);
}
const Clock = struct {
    s: []const u8,
    i: usize = 0,
    tm: c.struct_tm,
    pm: ?bool = null,
    century: ?c_int = null,
    dated: u8 = 0, // 1 month, 2 day of month, 4 day of year, 8 weekday
    epoch: ?i64 = null,

    fn number(self: *Clock, digits: usize, lo: c_int, hi: c_int) ?c_int {
        while (self.i < self.s.len and self.s[self.i] == ' ') self.i += 1;
        var n: c_int = 0;
        var k: usize = 0;
        while (k < digits and self.i < self.s.len and std.ascii.isDigit(self.s[self.i])) : (k += 1) {
            n = n * 10 + self.s[self.i] - '0';
            self.i += 1;
        }
        return if (k == 0 or n < lo or n > hi) null else n;
    }
    fn name(self: *Clock, list: []const []const u8) ?c_int {
        const rest = self.s[self.i..];
        for (list, 0..) |full, k| for ([_][]const u8{ full, full[0..@min(3, full.len)] }) |n| if (std.ascii.startsWithIgnoreCase(rest, n)) {
            self.i += n.len;
            return @intCast(k);
        };
        return null;
    }
    fn parse(self: *Clock, f: []const u8) bool {
        const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
        const days = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
        const tm = &self.tm;
        var k: usize = 0;
        while (k < f.len) : (k += 1) {
            if (std.ascii.isWhitespace(f[k])) {
                while (self.i < self.s.len and std.ascii.isWhitespace(self.s[self.i])) self.i += 1;
                continue;
            }
            if (f[k] != '%' or k + 1 == f.len) {
                if (self.i >= self.s.len or self.s[self.i] != f[k]) return false;
                self.i += 1;
                continue;
            }
            k += 1;
            while (k + 1 < f.len and (f[k] == 'E' or f[k] == 'O' or f[k] == '-' or f[k] == '_')) k += 1;
            switch (f[k]) {
                'a', 'A' => {
                    tm.tm_wday = self.name(&days) orelse return false;
                    self.dated |= 8;
                },
                'b', 'B', 'h' => {
                    tm.tm_mon = self.name(&months) orelse return false;
                    self.dated |= 1;
                },
                'd', 'e' => {
                    tm.tm_mday = self.number(2, 1, 31) orelse return false;
                    self.dated |= 2;
                },
                'm' => {
                    tm.tm_mon = (self.number(2, 1, 12) orelse return false) - 1;
                    self.dated |= 1;
                },
                'Y' => tm.tm_year = (self.number(4, 0, 9999) orelse return false) - 1900,
                'y' => {
                    const y = self.number(2, 0, 99) orelse return false;
                    tm.tm_year = if (y < 69) y + 100 else y;
                },
                'C' => self.century = self.number(2, 0, 99) orelse return false,
                'j' => {
                    tm.tm_yday = (self.number(3, 1, 366) orelse return false) - 1;
                    self.dated |= 4;
                },
                'H', 'k' => tm.tm_hour = self.number(2, 0, 23) orelse return false,
                'I', 'l' => tm.tm_hour = @mod(self.number(2, 1, 12) orelse return false, 12),
                'M' => tm.tm_min = self.number(2, 0, 59) orelse return false,
                'S' => tm.tm_sec = self.number(2, 0, 61) orelse return false,
                'p', 'P' => self.pm = (self.name(&.{ "am", "pm" }) orelse return false) == 1,
                'u', 'w' => {
                    tm.tm_wday = @mod(self.number(1, 0, 7) orelse return false, 7);
                    self.dated |= 8;
                },
                'U', 'W', 'V', 'g' => _ = self.number(2, 0, 99) orelse return false,
                'G' => _ = self.number(4, 0, 9999) orelse return false,
                's' => {
                    const from = self.i;
                    if (self.i < self.s.len and self.s[self.i] == '-') self.i += 1;
                    while (self.i < self.s.len and std.ascii.isDigit(self.s[self.i])) self.i += 1;
                    self.epoch = std.fmt.parseInt(i64, self.s[from..self.i], 10) catch return false;
                },
                'Z' => while (self.i < self.s.len and std.ascii.isAlphabetic(self.s[self.i])) {
                    self.i += 1;
                },
                'z' => {
                    if (self.i < self.s.len and self.s[self.i] == 'Z') {
                        self.i += 1;
                        continue;
                    }
                    if (self.i >= self.s.len or self.s[self.i] != '+' and self.s[self.i] != '-') return false;
                    self.i += 1;
                    _ = self.number(2, 0, 99) orelse return false;
                    if (self.i < self.s.len and self.s[self.i] == ':') self.i += 1;
                    _ = self.number(2, 0, 59);
                },
                'n', 't' => while (self.i < self.s.len and std.ascii.isWhitespace(self.s[self.i])) {
                    self.i += 1;
                },
                'T' => if (!self.parse("%H:%M:%S")) return false,
                'R' => if (!self.parse("%H:%M")) return false,
                'r' => if (!self.parse("%I:%M:%S %p")) return false,
                'D', 'x' => if (!self.parse("%m/%d/%y")) return false,
                'F' => if (!self.parse("%Y-%m-%d")) return false,
                'X' => if (!self.parse("%H:%M:%S")) return false,
                'c' => if (!self.parse("%a %b %e %H:%M:%S %Y")) return false,
                '%' => {
                    if (self.i >= self.s.len or self.s[self.i] != '%') return false;
                    self.i += 1;
                },
                else => return false,
            }
        }
        return true;
    }
};
fn fStrptime(in: Value, a: Args) E!Value {
    if (in != .str) return raise("strptime/1 requires string inputs and arguments", .{});
    if (a[0] != .str) return raise("strptime/1 requires string inputs and arguments", .{});
    var k = Clock{ .s = in.str, .tm = std.mem.zeroes(c.struct_tm) };
    k.tm.tm_wday = 8; // as the original: these stay if the text does not tell
    k.tm.tm_yday = 367;
    if (!k.parse(a[0].str) or k.i != in.str.len) return raise("date \"{s}\" does not match format \"{s}\"", .{ in.str, a[0].str });
    const tm = &k.tm;
    if (k.pm) |pm| if (pm) {
        tm.tm_hour += 12;
    };
    if (k.century) |x| tm.tm_year = @mod(tm.tm_year, 100) + (x - 19) * 100;
    if (k.epoch) |x| {
        var t: c.time_t = @intCast(x);
        _ = c.gmtime_r(&t, tm);
    } else if (k.dated & 3 == 3) {
        var copy = tm.*;
        copy.tm_hour = 0;
        copy.tm_min = 0;
        copy.tm_sec = 0;
        _ = c.timegm(&copy);
        tm.tm_wday = copy.tm_wday;
        tm.tm_yday = copy.tm_yday;
    } else if (k.dated & 4 != 0) {
        var copy = std.mem.zeroes(c.struct_tm);
        copy.tm_year = tm.tm_year;
        copy.tm_mday = tm.tm_yday + 1;
        _ = c.timegm(&copy);
        tm.tm_mon = copy.tm_mon;
        tm.tm_mday = copy.tm_mday;
        tm.tm_wday = copy.tm_wday;
    }
    return broken(tm, 0);
}

// ---- regular expressions
const Compiled = struct { re: []const u8, flags: []const u8, x: *pcre.Regex, global: bool, empty: bool };
var compiled: u.Vec(Compiled) = undefined;
fn regex(re: Value, flags: Value) E!*const Compiled {
    if (re != .str) return raise("{s} cannot be matched, as it is not a string", .{about(re)});
    if (flags != .null and flags != .str) return raise("{s} is not a string", .{about(flags)});
    const f: []const u8 = if (flags == .str) flags.str else "";
    for (compiled.items) |*k| if (same(k.re, re.str) and same(k.flags, f)) return k;
    var o = pcre.Options{ .dupnames = true };
    var global = false;
    var empty = true;
    for (f) |b| switch (b) {
        'g' => global = true,
        'i' => o.insensitive = true,
        'x' => o.extended = true,
        'p' => o.dotall = true,
        's' => {},
        'n' => empty = false,
        'l' => o.longest = true,
        else => return raise("{s} is not a valid modifier string", .{f}),
    };
    const x = pcre.compile(u.alloc.dupe(u8, re.str) catch "", o) orelse {
        const known = [_][2][]const u8{
            .{ "missing closing parenthesis", "end pattern with unmatched parenthesis" },
            .{ "unmatched closing parenthesis", "unmatched close parenthesis" },
            .{ "missing terminating ] for character class", "premature end of char-class" },
            .{ "quantifier does not follow a repeatable item", "target of repeat operator is not specified" },
        };
        var t = pcre.problem.text;
        for (known) |k| if (same(t, k[0])) {
            t = k[1];
        };
        return raise("Regex failure: {s}", .{t});
    };
    if (compiled.items.len >= 64) compiled.items.len = 0;
    compiled.push(.{ .re = u.alloc.dupe(u8, re.str) catch "", .flags = u.alloc.dupe(u8, f) catch "", .x = x, .global = global, .empty = empty });
    return &compiled.items[compiled.items.len - 1];
}
fn search(in: Value, a: Args, out: ?*val.Arr) E!bool {
    if (in != .str) return raise("{s} cannot be matched, as it is not a string", .{about(in)});
    const k = try regex(a[0], a[1]);
    const s = in.str;
    var from: usize = 0;
    var chars: usize = 0; // characters before `counted`
    var counted: usize = 0;
    var any = false;
    while (from <= s.len) {
        const g = k.x.exec(s, from) orelse {
            if (k.x.limited) return raise("Regex failure: too much backtracking", .{});
            break;
        };
        const at = g[0];
        const end = g[1];
        if (end > at) from = end else {
            from = if (end < s.len) end + (std.unicode.utf8ByteSequenceLength(s[end]) catch 1) else end + 1;
            if (!k.empty) {
                if (!k.global) break;
                continue;
            }
        }
        any = true;
        const o = out orelse break;
        chars += length(s[counted..at]);
        counted = at;
        const m = val.object();
        m.put("offset", Value.int(chars));
        m.put("length", Value.int(length(s[at..end])));
        m.put("string", .{ .str = s[at..end] });
        const l = val.array(g.len / 2 - 1);
        for (1..g.len / 2) |i| {
            const e = val.object();
            const name: Value = if (k.x.names[i]) |n| .{ .str = n } else .null;
            if (g[2 * i] == pcre.unset or g[2 * i + 1] == pcre.unset) {
                e.put("offset", Value.int(-1));
                e.put("string", .null);
                e.put("length", Value.int(0));
            } else {
                const t = s[g[2 * i]..g[2 * i + 1]];
                e.put("offset", Value.int(if (g[2 * i] >= at) chars + length(s[at..g[2 * i]]) else length(s[0..g[2 * i]])));
                if (t.len == 0) e.put("string", .{ .str = "" });
                e.put("length", Value.int(length(t)));
                e.put("string", .{ .str = t });
            }
            e.put("name", name);
            l.push(.{ .obj = e });
        }
        m.put("captures", .{ .arr = l });
        o.push(.{ .obj = m });
        if (!k.global) break;
    }
    return any;
}
fn fTest(in: Value, a: Args) E!Value {
    return Value.of(try search(in, a, null));
}
fn fMatch(in: Value, a: Args) E!Value {
    const r = val.array(0);
    _ = try search(in, a, r);
    return .{ .arr = r };
}
/// match("re") and match(["re", "flags"])
fn fRe(_: Value, a: Args) E!Value {
    if (a[0] == .str) return val.arrayOf(&.{ a[0], .null });
    if (a[0] == .arr and a[0].arr.items().len > 0) return a[0];
    return raise("{s} not a string or array", .{a[0].kind()});
}
fn fCaptures(in: Value, _: Args) E!Value {
    const o = val.object();
    for ((try index(in, .{ .str = "captures" })).arr.items()) |v| {
        const name = v.obj.get("name").?;
        if (name == .str) o.put(name.str, v.obj.get("string").?);
    }
    return .{ .obj = o };
}
/// What is between the matches (in) of the text a[0].
fn fPieces(in: Value, a: Args) E!Value {
    const r = val.array(0);
    var rest = a[0].str;
    var done: f64 = 0;
    for (in.arr.items()) |m| {
        const at = m.obj.get("offset").?.float();
        const n = skipChars(rest, @intFromFloat(@max(0, at - done)));
        r.push(.{ .str = rest[0..n] });
        const len = m.obj.get("string").?.str.len;
        rest = rest[n + len ..];
        done = at + m.obj.get("length").?.float();
    }
    r.push(.{ .str = rest });
    return .{ .arr = r };
}
/// The text a[0] with its matches (in) replaced: a[1] has the replacements of each.
fn fJoin(in: Value, a: Args) E!Value {
    const pieces = (try fPieces(in, a[0..1])).arr;
    var out = u.Vec(Value).init(u.alloc);
    defer out.deinit();
    for (a[1].arr.items(), 0..) |list, i| for (list.arr.items(), 0..) |x, k| {
        if (k == out.items.len) out.push(.null);
        const gap = try binary(.add, pieces.items()[i], x);
        out.items[k] = try binary(.add, out.items[k], gap);
    };
    const last = pieces.items()[pieces.len - 1];
    const r = val.array(out.items.len);
    for (out.items) |v| r.push(try binary(.add, v, last));
    return .{ .arr = r };
}

// ---------------------------------------------------------------- input
const Input = struct {
    files: []const []const u8 = &.{},
    file: usize = 0,
    fd: i32 = -1,
    name: ?[]const u8 = null,
    buf: []u8 = &.{},
    pos: usize = 0,
    end: usize = 0,
    newlines: usize = 0, // before buf[0]
    parser: val.Parser = undefined,
    raw: bool = false,
    slurp: bool = false,
    stream: bool = false,
    stream_errors: bool = false,
    done: bool = false,
    failed: bool = false, // some file could not be read
    events: u.Vec(Value) = undefined, // --stream: still to be given
    event: usize = 0,
    begun: bool = false,
    first: bool = true,

    /// More bytes, or false at the end of everything.
    fn fill(self: *Input) bool {
        if (self.pos == self.end) {
            self.newlines += std.mem.count(u8, self.buf[0..self.end], "\n");
            self.pos = 0;
            self.end = 0;
        } else if (self.end == self.buf.len) {
            const n = self.end - self.pos;
            const b = u.alloc.alloc(u8, if (n <= self.buf.len / 2) self.buf.len else self.buf.len *| 2) catch @panic("out of memory");
            self.newlines += std.mem.count(u8, self.buf[0..self.pos], "\n");
            @memcpy(b[0..n], self.buf[self.pos..self.end]);
            u.alloc.free(self.buf);
            self.buf = b;
            self.pos = 0;
            self.end = n;
        }
        if (self.buf.len == 0) self.buf = u.alloc.alloc(u8, 1 << 16) catch @panic("out of memory");
        while (true) {
            if (self.fd < 0) {
                if (self.file >= self.files.len) return false;
                const f = self.files[self.file];
                self.file += 1;
                if (f.len == 0) {
                    self.fd = 0;
                    self.name = "<stdin>";
                } else {
                    const z = u.zstr(f);
                    defer u.alloc.free(z);
                    const rc = u.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
                    if (!u.ok(rc)) {
                        u.flush();
                        u.errf("jq: error: Could not open file {s}: {s}\n", .{ f, u.strerr(u.errno(rc)) });
                        self.failed = true;
                        continue;
                    }
                    self.fd = @intCast(rc);
                    self.name = f;
                }
            }
            const rc = linux.read(self.fd, self.buf.ptr + self.end, self.buf.len - self.end);
            if (u.errno(rc) == .INTR) continue;
            if (!u.ok(rc)) {
                u.flush();
                u.errf("jq: error: Input error: {s}\n", .{u.strerr(u.errno(rc))});
                self.failed = true;
            }
            if (u.ok(rc) and rc > 0) {
                self.end += rc;
                if (self.first) { // a byte order mark
                    self.first = false;
                    if (std.mem.startsWith(u8, self.buf[0..self.end], "\xef\xbb\xbf")) self.pos = 3;
                    if (self.pos == self.end) continue;
                }
                return true;
            }
            if (self.fd > 0) _ = linux.close(self.fd);
            self.fd = -1;
        }
    }
    /// Lines read so far: the original reads line by line.
    fn lines(self: *Input) usize {
        const now = self.newlines + std.mem.count(u8, self.buf[0..self.pos], "\n");
        if (self.pos == 0 or self.buf[self.pos - 1] == '\n') return now;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buf[self.pos..self.end], '\n') != null) return now + 1;
            if (self.fd < 0 or self.end - self.pos > 1 << 16) return now;
            const at = self.pos;
            if (at == self.end) { // keep what has been counted
                if (!self.fill()) return now;
                continue;
            }
            if (!self.fill()) return now;
        }
    }
    fn line(self: *Input) ?[]const u8 {
        var from: usize = 0;
        while (true) {
            const have = self.buf[self.pos..self.end];
            if (std.mem.indexOfScalarPos(u8, have, from, '\n')) |n| {
                self.pos += n + 1;
                return have[0..n];
            }
            from = have.len;
            if (!self.fill()) {
                if (self.pos == self.end) return null;
                self.pos = self.end;
                return have;
            }
        }
    }
    /// The next value of the text itself.
    fn parse(self: *Input) error{Broken}!?Value {
        while (true) {
            switch (self.parser.feed(self.buf[0..self.end], &self.pos)) {
                .value => |v| return v,
                .broken => return error.Broken,
                .more => {},
            }
            if (!self.fill()) break;
        }
        if (self.done) return null;
        self.done = true;
        return self.parser.end() catch {
            self.parser.problem = u.allocPrint(u.alloc, "{s} at EOF", .{self.parser.problem}) catch "";
            return error.Broken;
        };
    }
};
var input: Input = .{};
/// The events of --stream for a value.
fn events(v: Value, path: *val.Arr, top: bool) void {
    const n = switch (v) {
        .arr => |a| a.items().len,
        .obj => |o| o.items().len,
        else => 0,
    };
    if (n == 0) return input.events.push(val.arrayOf(&.{ .{ .arr = path }, v }));
    for (0..n) |i| {
        const p = val.array(path.items().len + 1);
        for (path.items()) |k| p.push(k);
        p.push(if (v == .arr) Value.int(i) else .{ .str = v.obj.items()[i].key });
        events(if (v == .arr) v.arr.items()[i] else v.obj.items()[i].val, p, false);
        if (i + 1 == n) input.events.push(val.arrayOf(&.{.{ .arr = p }}));
    }
    _ = top;
}
/// The events of what is open when the text breaks off.
fn partial(p: *val.Parser) *val.Arr {
    const path = val.array(p.stack.items.len);
    for (p.stack.items) |s| {
        const n = switch (s.box) {
            .arr => |a| a.items().len,
            else => s.box.obj.items().len,
        };
        for (0..n) |i| {
            const q = val.arrayOf(path.items()).arr;
            q.push(if (s.box == .arr) Value.int(i) else .{ .str = s.box.obj.items()[i].key });
            events(if (s.box == .arr) s.box.arr.items()[i] else s.box.obj.items()[i].val, q, false);
        }
        path.push(if (s.box == .arr) Value.int(n) else if (s.key) |k| .{ .str = k } else .null);
    }
    return path;
}
var ending: ?[]const u8 = null; // a parse error that ends everything
fn nextInput() E!?Value {
    if (input.raw) {
        if (input.slurp) {
            if (input.begun) return null;
            input.begun = true;
            while (input.fill()) if (input.end == input.buf.len) {} else {
                // keep it all: only a full buffer grows
                if (input.pos == input.end) break;
            };
            return val.string(val.valid(input.buf[input.pos..input.end]));
        }
        const l = input.line() orelse return null;
        return val.string(val.valid(l));
    }
    if (input.slurp) {
        if (input.begun) return null;
        input.begun = true;
        const a = val.array(0);
        input.slurp = false;
        defer input.slurp = true;
        while (try nextInput()) |v| a.push(v);
        if (ending != null) return null;
        return .{ .arr = a };
    }
    while (true) {
        if (input.event < input.events.items.len) {
            input.event += 1;
            return input.events.items[input.event - 1];
        }
        if (ending != null) return null;
        const v = input.parse() catch {
            const p = &input.parser;
            const why = u.allocPrint(u.alloc, "{s} at line {d}, column {d}", .{ p.problem, p.line, p.column }) catch "";
            if (p.seq) {
                u.flush();
                u.errf("jq: ignoring parse error: {s}\n", .{why});
                p.waiting = !std.mem.startsWith(u8, p.problem, "Truncated");
                const next = p.next;
                p.clear();
                p.next = next;
                if (p.next != null) p.next = null;
                if (input.done) return null;
                continue;
            }
            if (!input.stream) {
                ending = why;
                return null;
            }
            input.events.items.len = 0;
            input.event = 0;
            const at = partial(p);
            if (input.stream_errors) {
                input.events.push(val.arrayOf(&.{ .{ .str = why }, .{ .arr = at } }));
                ending = "";
            } else ending = why;
            continue;
        } orelse return null;
        if (!input.stream) return v;
        input.events.items.len = 0;
        input.event = 0;
        events(v, val.array(0), true);
    }
}

// ---------------------------------------------------------------- command line
const Out = struct {
    style: val.Style = .{ .indent = 2 },
    raw: bool = false,
    join: bool = false,
    nul: bool = false,
    seq: bool = false,
    unbuffered: bool = false,
    last: ?Value = null, // for -e
    any: bool = false,
    truthy: bool = false,
    text: u.Vec(u8) = undefined,

    fn print(self: *Out, v: Value) E!void {
        const t = &self.text;
        t.items.len = 0;
        self.any = true;
        self.truthy = v.truthy();
        if (self.seq) t.push(0x1e);
        if (self.raw and v == .str) {
            if (self.nul and std.mem.indexOfScalar(u8, v.str, 0) != null) return raise("Cannot dump a string containing NUL with --raw-output0 option", .{});
            if (self.style.ascii) val.quote(t, v.str, true) else t.pushSlice(v.str);
        } else val.dump(t, v, self.style);
        if (!self.join) t.push(if (self.nul) 0 else '\n');
        u.out(t.items);
        if (self.unbuffered) u.flush();
        if (t.items.len > 1 << 20) t.* = blk: {
            t.deinit();
            break :blk .init(u.alloc);
        };
    }
};
var output: Out = .{};
fn deliver(_: *const Cb, it: Item) E!void {
    return output.print(it.v);
}
const usage_text =
    \\jq - commandline JSON processor [version 1.8.1 compatible (cmdbox)]
    \\
    \\Usage:       jq [options] <jq filter> [file...]
    \\       jq [options] --args <jq filter> [strings...]
    \\       jq [options] --jsonargs <jq filter> [JSON_TEXTS...]
    \\
    \\jq is a tool for processing JSON inputs, applying the given filter to
    \\its JSON text inputs and producing the filter's results as JSON on
    \\standard output.
    \\
    \\The simplest filter is ., which copies jq's input to its output
    \\unmodified except for formatting.
    \\
    \\Example:
    \\
    \\       $ echo '{"foo": 0}' | jq .
    \\       {
    \\         "foo": 0
    \\       }
    \\
    \\Command options:
    \\  -n, --null-input          use `null` as the single input value;
    \\  -R, --raw-input           read each line as string instead of JSON;
    \\  -s, --slurp               read all inputs into an array and use it as
    \\                            the single input value;
    \\  -c, --compact-output      compact instead of pretty-printed output;
    \\  -r, --raw-output          output strings without escapes and quotes;
    \\      --raw-output0         implies -r and output NUL after each output;
    \\  -j, --join-output         implies -r and output without newline after
    \\                            each output;
    \\  -a, --ascii-output        output strings by only ASCII characters
    \\                            using escape sequences;
    \\  -S, --sort-keys           sort keys of each object on output;
    \\  -C, --color-output        colorize JSON output;
    \\  -M, --monochrome-output   disable colored output;
    \\      --tab                 use tabs for indentation;
    \\      --indent n            use n spaces for indentation (max 7 spaces);
    \\      --unbuffered          flush output stream after each output;
    \\      --stream              parse the input value in streaming fashion;
    \\      --stream-errors       implies --stream and report parse error as
    \\                            an array;
    \\      --seq                 parse input/output as application/json-seq;
    \\  -f, --from-file           load the filter from a file;
    \\  -L, --library-path dir    search modules from the directory;
    \\      --arg name value      set $name to the string value;
    \\      --argjson name value  set $name to the JSON value;
    \\      --slurpfile name file set $name to an array of JSON values read
    \\                            from the file;
    \\      --rawfile name file   set $name to string contents of file;
    \\      --args                consume remaining arguments as positional
    \\                            string values;
    \\      --jsonargs            consume remaining arguments as positional
    \\                            JSON values;
    \\  -e, --exit-status         set exit status code based on the output;
    \\  -V, --version             show the version;
    \\  -h, --help                show the help;
    \\  --                        terminates argument processing;
    \\
    \\Named arguments are also available as $ARGS.named[], while
    \\positional arguments are available as $ARGS.positional[].
    \\
;
fn bad(comptime fmt: []const u8, args: anytype) u8 {
    u.errf("jq: " ++ fmt ++ "\nUse jq --help for help with command-line options,\nor see the jq manpage, or online docs  at https://jqlang.org\n", args);
    return 2;
}
var colors = [8][]const u8{ "\x1b[0;90m", "\x1b[0;39m", "\x1b[0;39m", "\x1b[0;39m", "\x1b[0;32m", "\x1b[1;39m", "\x1b[1;39m", "\x1b[1;34m" };
fn setColors(spec: []const u8) bool {
    var it = std.mem.splitScalar(u8, spec, ':');
    var k: usize = 0;
    var new = colors;
    while (it.next()) |s| : (k += 1) {
        for (s) |b| if (!std.ascii.isDigit(b) and b != ';') return false;
        if (k < 8) new[k] = u.allocPrint(u.alloc, "\x1b[{s}m", .{s}) catch "";
    }
    colors = new;
    return true;
}
fn constantOf(n: *const Node) ?Value {
    if (!n.single) return null;
    val.permanent = true;
    defer val.permanent = false;
    return value(n, null, .null) catch null;
}

pub fn run(args: []const []const u8) u8 {
    // recursion in jq programs is recursion here
    var room: usize = 8 << 20;
    if (std.posix.getrlimit(.STACK)) |have| {
        var lim = have;
        const want: usize = 120 << 20;
        if (lim.cur < want) {
            lim.cur = @min(lim.max, want);
            std.posix.setrlimit(.STACK, lim) catch {};
        }
        const now = std.posix.getrlimit(.STACK) catch have;
        room = @intCast(@min(now.cur, want));
    } else |_| {}
    stack_end = @frameAddress() -| (room - @min(room / 4, 1 << 20));

    lang.setup();
    lang.library = .{ .natives = findNative, .formats = isFormat, .constant = constantOf };
    compiled = .init(u.alloc);
    input.parser = .init();
    input.events = .init(u.alloc);
    output.text = .init(u.alloc);
    val.permanent = true;
    const named = val.object();
    const positional = val.array(0);
    val.permanent = false;

    var program: ?[]const u8 = null;
    var files = u.Vec([]const u8).init(u.alloc);
    var dirs = u.Vec([]const u8).init(u.alloc);
    var from_file = false;
    var null_input = false;
    var exit_status = false;
    var rest: enum { files, strings, json } = .files;
    var options = true;
    var color: ?bool = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!options or a.len < 2 or a[0] != '-' or (a[1] != '-' and !std.ascii.isAlphabetic(a[1]))) {
            if (program == null) program = a else switch (rest) {
                .files => files.push(a),
                .strings => positional.push(.{ .str = val.valid(a) }),
                .json => {
                    val.permanent = true;
                    defer val.permanent = false;
                    const l = lang.readAll(a) orelse return bad("invalid JSON text passed to --jsonargs", .{});
                    if (l.len != 1) return bad("invalid JSON text passed to --jsonargs", .{});
                    positional.push(l.items()[0]);
                },
            }
            continue;
        }
        if (same(a, "--")) {
            options = false;
            continue;
        }
        if (a[1] != '-') {
            var k: usize = 1;
            while (k < a.len) : (k += 1) switch (a[k]) {
                'n' => null_input = true,
                'R' => input.raw = true,
                's' => input.slurp = true,
                'c' => output.style.indent = null,
                'r' => output.raw = true,
                'j' => {
                    output.raw = true;
                    output.join = true;
                },
                'a' => output.style.ascii = true,
                'S' => output.style.sort = true,
                'C' => color = true,
                'M' => color = false,
                'f' => from_file = true,
                'e' => exit_status = true,
                'L' => {
                    if (k + 1 < a.len) dirs.push(a[k + 1 ..]) else {
                        i += 1;
                        if (i >= args.len) return bad("-L takes a parameter: (e.g. -L /search/path or -L/search/path)", .{});
                        dirs.push(args[i]);
                    }
                    break;
                },
                'h' => {
                    u.out(usage_text);
                    return 0;
                },
                'V' => {
                    u.out("jq-1.8.1\n");
                    return 0;
                },
                else => return bad("Unknown option -{s}", .{a[k .. k + 1]}),
            };
            continue;
        }
        const o = a[2..];
        const Flag = struct { []const u8, *bool };
        const flags = [_]Flag{
            .{ "null-input", &null_input },           .{ "raw-input", &input.raw },         .{ "slurp", &input.slurp },                 .{ "raw-output", &output.raw },
            .{ "ascii-output", &output.style.ascii }, .{ "sort-keys", &output.style.sort }, .{ "from-file", &from_file },               .{ "exit-status", &exit_status },
            .{ "unbuffered", &output.unbuffered },    .{ "stream", &input.stream },         .{ "stream-errors", &input.stream_errors }, .{ "seq", &output.seq },
        };
        const known = for (flags) |f| {
            if (same(f[0], o)) {
                f[1].* = true;
                break true;
            }
        } else false;
        if (known) continue;
        if (same(o, "compact-output")) output.style.indent = null else if (same(o, "raw-output0")) {
            output.raw = true;
            output.nul = true;
        } else if (same(o, "join-output")) {
            output.raw = true;
            output.join = true;
        } else if (same(o, "color-output")) color = true else if (same(o, "monochrome-output")) color = false else if (same(o, "tab")) {
            output.style.indent = 1;
            output.style.tab = true;
        } else if (same(o, "indent")) {
            i += 1;
            if (i >= args.len) return bad("--indent takes one parameter", .{});
            const n = std.fmt.parseInt(i32, args[i], 10) catch -9;
            if (n < -1 or n > 7) return bad("--indent takes a number between -1 and 7", .{});
            output.style.tab = n < 0;
            output.style.indent = if (n < 0) 1 else @intCast(n);
        } else if (same(o, "library-path")) {
            i += 1;
            if (i >= args.len) return bad("--library-path takes a parameter: (e.g. --library-path /search/path)", .{});
            dirs.push(args[i]);
        } else if (same(o, "arg") or same(o, "argjson") or same(o, "slurpfile") or same(o, "rawfile")) {
            const json = same(o, "argjson");
            if (i + 2 >= args.len) return bad("--{s} takes two parameters (e.g. --{s} {s})", .{ o, o, @as([]const u8, if (json) "varname text" else if (o[0] == 'a') "varname value" else "varname filename") });
            const name = args[i + 1];
            const text_ = args[i + 2];
            i += 2;
            if (named.get(name) != null) continue;
            if (same(o, "arg")) named.put(name, .{ .str = val.valid(text_) }) else if (json) {
                val.permanent = true;
                defer val.permanent = false;
                const l = lang.readAll(text_) orelse return bad("invalid JSON text passed to --argjson", .{});
                if (l.len != 1) return bad("invalid JSON text passed to --argjson", .{});
                named.put(name, l.items()[0]);
            } else {
                const data = lang.readFile(text_) orelse {
                    u.errf("jq: Bad JSON in --{s} {s} {s}: Could not open {s}: {s}\n", .{ o, name, text_, text_, u.strerr(if (u.stat(text_, true) == null) .NOENT else .ACCES) });
                    return 2;
                };
                val.permanent = true;
                defer val.permanent = false;
                if (o[0] == 'r') named.put(name, .{ .str = val.valid(data) }) else named.put(name, .{ .arr = lang.readAll(data) orelse {
                    u.errf("jq: Bad JSON in --{s} {s} {s}: {s}\n", .{ o, name, text_, lang.data_problem });
                    return 2;
                } });
            }
        } else if (same(o, "args")) rest = .strings else if (same(o, "jsonargs")) rest = .json else if (same(o, "help")) {
            u.out(usage_text);
            return 0;
        } else if (same(o, "version")) {
            u.out("jq-1.8.1\n");
            return 0;
        } else if (same(o, "build-configuration")) {
            u.out("cmdbox\n");
            return 0;
        } else return bad("Unknown option {s}", .{a});
    }
    if (input.stream_errors) input.stream = true;
    input.parser.seq = output.seq;
    if (program == null) {
        if (from_file or u.isTty(0) and u.isTty(1)) {
            u.err(usage_text[0 .. std.mem.indexOf(u8, usage_text, "Command options").? - 1]);
            return 2;
        }
        program = ".";
    }
    if (dirs.items.len == 0) dirs.pushSlice(&.{ "~/.jq", "$ORIGIN/../lib/jq", "$ORIGIN/../lib" });
    lang.search = dirs.items;
    if (from_file) {
        const f = program.?;
        program = lang.readFile(f) orelse {
            u.errf("jq: Could not open {s}: {s}\n", .{ f, u.strerr(if (u.stat(f, true) == null) .NOENT else .ACCES) });
            return 2;
        };
    }
    // colors
    const no_color = if (u.getEnv("NO_COLOR")) |x| x.len > 0 else false;
    if (color orelse (u.isTty(1) and !no_color)) {
        if (u.getEnv("JQ_COLORS")) |s| if (!setColors(s)) u.err("Failed to set $JQ_COLORS\n");
        output.style.colors = &colors;
    }
    if (u.isTty(1)) output.unbuffered = true;

    val.permanent = true;
    const globals = val.object();
    for (named.items()) |e| globals.put(e.key, e.val);
    const all = val.object();
    all.put("positional", .{ .arr = positional });
    all.put("named", .{ .obj = named });
    globals.put("ARGS", .{ .obj = all });
    val.permanent = false;
    globals.put("ENV", fEnv(.null, &.{}) catch .null);
    lang.globals = globals;

    const home: ?[]const u8 = if (u.getEnv("HOME")) |h| blk: {
        const f = u.joinPath(h, ".jq");
        const st = u.stat(f, true) orelse break :blk null;
        break :blk if (st.mode & linux.S.IFMT == linux.S.IFREG) f else null;
    } else null;
    const prog = lang.compile(program.?, home) orelse return 3;
    const none = [_][]const u8{""};
    input.files = if (files.items.len > 0) files.items else &none;

    var code: u8 = 0;
    const sink = Cb{ .f = deliver };
    var once = null_input;
    while (true) {
        const v: Value = if (null_input) blk: {
            if (!once) break;
            once = false;
            break :blk .null;
        } else (nextInput() catch null) orelse break;
        code = 0; // the last input decides
        eval(prog.node, prog.env, .{ .v = v }, &sink) catch |e| switch (e) {
            error.Halt => {
                u.flush();
                return exit_code;
            },
            error.Break => {
                u.flush();
                u.err("jq: error (at <unknown>): break\n");
                code = 5;
            },
            error.Raise => {
                u.flush();
                code = 5;
                const where = if (input.name) |n| u.allocPrint(u.alloc, "{s}:{d}", .{ n, input.lines() }) catch "" else "<unknown>";
                if (thrown == .str) u.errf("jq: error (at {s}): {s}\n", .{ where, thrown.str }) else u.errf("jq: error (at {s}) (not a string): {s}\n", .{ where, val.json(thrown) });
            },
        };
        if (input.event >= input.events.items.len) {
            input.events.items.len = 0;
            input.event = 0;
            // a value that the parser holds would be lost
            if (input.parser.stack.items.len == 0 and input.parser.next == null) val.release();
        }
    }
    u.flush();
    if (ending) |why| if (why.len > 0) {
        u.errf("jq: parse error: {s}\n", .{why});
        return 5;
    };
    if (input.failed) return 2;
    if (code != 0) return code;
    if (exit_status) return if (!output.any) 4 else if (output.truthy) 0 else 1;
    return 0;
}
