// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// The jq language: text to tree. Names are resolved here, to a number of steps up the chain of
// definitions and variables that exists when the program runs (see Env).
const std = @import("std");
const u = @import("util.zig");
const val = @import("jqvalue.zig");
const Value = val.Value;

pub const Op = enum { add, sub, mul, div, mod, eq, ne, lt, le, gt, ge };
pub const Pattern = union(enum) {
    variable: usize, // its number among the variables of all patterns
    array: []const *Pattern,
    object: []const Field,
    pub const Field = struct { key: *Node, variable: ?usize, sub: ?*Pattern };
};
pub const Patterns = struct { list: []const *Pattern, count: usize };
pub const Def = struct { name: []const u8, params: []const Param, body: *Node = undefined };
pub const Param = struct { name: []const u8, variable: bool };
pub const Special = enum { empty, @"error", error_with, path, select, limit, skip, first, last, input, getpath, range, recurse, debug, halt, builtins, input_line_number };
pub const Kind = union(enum) {
    identity,
    index: struct { of: *Node, key: *Node },
    slice: struct { of: *Node, from: ?*Node, to: ?*Node },
    iterate: *Node,
    constant: Value,
    text: struct { format: ?[]const u8, parts: []const *Node },
    format: []const u8,
    array: ?*Node,
    object: []const [2]*Node,
    neg: *Node,
    pipe: [2]*Node,
    comma: [2]*Node,
    binary: struct { op: Op, a: *Node, b: *Node },
    both: [2]*Node, // and
    either: [2]*Node, // or
    alternative: [2]*Node, // a // b
    assign: struct { to: *Node, from: *Node },
    modify: struct { to: *Node, f: *Node },
    arith: struct { op: ?Op, to: *Node, from: *Node }, // null: //=
    cond: struct { c: *Node, yes: *Node, no: ?*Node },
    attempt: struct { body: *Node, handler: ?*Node },
    bind: struct { from: *Node, to: Patterns, body: *Node },
    reduce: struct { from: *Node, to: Patterns, init: *Node, update: *Node },
    foreach: struct { from: *Node, to: Patterns, init: *Node, update: *Node, extract: ?*Node },
    define: struct { def: *Def, rest: *Node },
    variable: usize, // steps up
    closure: usize, // a parameter
    call: struct { steps: usize, home: ?*Env, args: []const *Node },
    native: struct { index: usize, args: []const *Node },
    special: struct { what: Special, args: []const *Node },
    label: *Node,
    leave: usize, // break: steps up
};
pub const Node = struct {
    k: Kind,
    single: bool = false, // always gives exactly one result, or an error
};

/// What a running program sees: one link per definition or variable.
pub const Env = struct {
    up: ?*const Env,
    u: union(enum) {
        value: Value,
        closure: struct { node: *const Node, env: ?*const Env },
        def: struct { def: *const Def, home: ?*const Env },
        label: usize,
    },
};
const Scope = struct {
    up: ?*Scope,
    name: []const u8,
    kind: union(enum) { variable, closure, label, def: struct { params: usize, home: ?*Env } },
};

pub const Library = struct {
    natives: *const fn (name: []const u8, args: usize) ?usize,
    formats: *const fn (name: []const u8) bool,
    constant: *const fn (n: *const Node) ?Value,
};
pub var library: Library = undefined;
pub var search: []const []const u8 = &.{};
/// Variables from the command line.
pub var globals: *val.Obj = undefined;
pub var failed: usize = 0;
/// Definitions of the prelude that were used: name/count -> Env
var ready: std.StringHashMap(*Env) = undefined;
var modules: std.StringHashMap(*Module) = undefined;
pub fn setup() void {
    ready = .init(u.alloc);
    modules = .init(u.alloc);
}
const Module = struct { env: ?*Env, scope: ?*Scope, meta: Value, defs: []const *Def };

fn create(v: anytype) *@TypeOf(v) {
    const p = u.alloc.create(@TypeOf(v)) catch @panic("out of memory");
    p.* = v;
    return p;
}

// ---------------------------------------------------------------- words
const Token = struct {
    kind: enum { end, bad, number, word, variable, field, format, quote, sign },
    text: []const u8 = "", // word, sign, name without its dot or $
    at: usize = 0,
    len: usize = 0,
};
const signs = [_][]const u8{ "?//=", "?//", "//=", "..", "|=", "+=", "-=", "*=", "/=", "%=", "==", "!=", "<=", ">=", "//", ".", "[", "]", "(", ")", "{", "}", ":", ";", ",", "|", "=", "+", "-", "*", "/", "%", "<", ">", "?", "$" };
const keywords = [_][]const u8{ "def", "if", "then", "elif", "else", "end", "as", "reduce", "foreach", "try", "catch", "label", "import", "include", "and", "or", "__loc__", "module" };
fn isKeyword(s: []const u8) bool {
    return for (keywords) |k| {
        if (u.same(k, s)) break true;
    } else false;
}

pub const Parser = struct {
    text: []const u8,
    name: []const u8 = "<top-level>",
    dir: []const u8 = ".", // of the file, for modules
    i: usize = 0,
    t: Token = .{ .kind = .end },
    before: Token = .{ .kind = .end },
    scope: ?*Scope = null,
    base: ?*Scope = null, // of modules and the library
    quiet: bool = false,

    const Error = error{Syntax};

    fn isWordByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }
    fn blank(self: *Parser) void {
        const t = self.text;
        while (self.i < t.len) {
            const c = t[self.i];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') self.i += 1 else if (c == '#') {
                while (self.i < t.len) : (self.i += 1) {
                    if (t[self.i] == '\\' and self.i + 1 < t.len) { // an escaped end of line goes on
                        self.i += 1;
                        if (t[self.i] == '\r' and self.i + 1 < t.len and t[self.i + 1] == '\n') self.i += 1;
                        continue;
                    }
                    if (t[self.i] == '\n') break;
                }
            } else break;
        }
    }
    fn name_(self: *Parser) void { // a::b
        const t = self.text;
        while (true) {
            while (self.i < t.len and isWordByte(t[self.i])) self.i += 1;
            if (std.mem.startsWith(u8, t[self.i..], "::") and self.i + 2 < t.len and isWordByte(t[self.i + 2]) and !std.ascii.isDigit(t[self.i + 2])) self.i += 2 else return;
        }
    }
    fn next(self: *Parser) void {
        self.before = self.t;
        self.blank();
        const t = self.text;
        const from = self.i;
        if (from >= t.len) {
            self.t = .{ .kind = .end, .at = t.len };
            return;
        }
        const c = t[from];
        const d = if (from + 1 < t.len) t[from + 1] else 0;
        const begins = std.ascii.isAlphabetic(d) or d == '_';
        self.t = .{ .kind = .bad, .at = from, .text = t[from..][0..1] };
        if (c == '"') {
            self.t.kind = .quote;
            self.i += 1;
        } else if (std.ascii.isDigit(c) or c == '.' and std.ascii.isDigit(d)) {
            var i = from;
            while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
            if (i < t.len and t[i] == '.') i += 1;
            while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
            if (i < t.len and t[i] | 32 == 'e') {
                var k = i + 1;
                if (k < t.len and (t[k] == '+' or t[k] == '-')) k += 1;
                if (k < t.len and std.ascii.isDigit(t[k])) {
                    while (k < t.len and std.ascii.isDigit(t[k])) k += 1;
                    i = k;
                }
            }
            self.i = i;
            self.t.kind = .number;
            self.t.text = t[from..i];
        } else if (std.ascii.isAlphabetic(c) or c == '_') {
            self.name_();
            self.t.kind = .word;
            self.t.text = t[from..self.i];
        } else if (c == '@' and isWordByte(d)) {
            self.i += 1;
            while (self.i < t.len and isWordByte(t[self.i])) self.i += 1;
            self.t.kind = .format;
            self.t.text = t[from + 1 .. self.i];
        } else if ((c == '.' or c == '$') and begins) {
            self.i += 1;
            if (c == '$') self.name_() else while (self.i < t.len and isWordByte(t[self.i])) self.i += 1;
            self.t.kind = if (c == '.') .field else .variable;
            self.t.text = t[from + 1 .. self.i];
        } else for (signs) |s| if (std.mem.startsWith(u8, t[from..], s)) {
            self.i += s.len;
            self.t.kind = .sign;
            self.t.text = s;
            break;
        };
        if (self.i == from) self.i += 1;
        self.t.len = self.i - from;
    }
    fn is(self: *const Parser, s: []const u8) bool {
        return (self.t.kind == .sign or self.t.kind == .word) and u.same(self.t.text, s);
    }
    fn eat(self: *Parser, s: []const u8) bool {
        if (!self.is(s)) return false;
        self.next();
        return true;
    }
    fn expect(self: *Parser, s: []const u8) Error!void {
        if (!self.eat(s)) return self.unexpected(s);
    }

    // ---- messages
    fn show(self: *Parser, at: usize, len: usize, comptime fmt: []const u8, args: anytype) void {
        failed += 1;
        if (self.quiet) return;
        const t = self.text;
        const from = if (std.mem.lastIndexOfScalar(u8, t[0..at], '\n')) |n| n + 1 else 0;
        const to = std.mem.indexOfScalarPos(u8, t, at, '\n') orelse t.len;
        u.flush();
        u.err("jq: error: ");
        u.errf(fmt, args);
        u.errf(" at {s}, line {d}, column {d}:\n    {s}\n    ", .{ self.name, std.mem.count(u8, t[0..at], "\n") + 1, at - from + 1, t[from..to] });
        for (from..at) |_| u.err(" ");
        for (0..@max(1, @min(len, to - at))) |_| u.err("^");
        u.err("\n");
    }
    fn unexpected(self: *Parser, wanted: []const u8) Error {
        const t = self.t;
        const what = switch (t.kind) {
            .end => "end of file",
            .bad => "INVALID_CHARACTER",
            .number => "LITERAL",
            .word => if (isKeyword(t.text)) t.text else "IDENT",
            .variable => if (u.same(t.text, "__loc__")) "'$'" else "BINDING",
            .field => "FIELD",
            .format => "FORMAT",
            .quote => "QQSTRING_START",
            .sign => t.text,
        };
        const q: []const u8 = if (t.kind == .sign and t.text.len == 1) "'" else "";
        var at = t.at;
        if (t.kind == .end) at = if (self.text.len > 0) self.text.len - 1 else 0;
        const expecting: []const u8 = if (wanted.len > 0) ", expecting " else "";
        const w: []const u8 = if (wanted.len == 1) "'" else "";
        self.show(at, @max(t.len, 1), "syntax error, unexpected {s}{s}{s}{s}{s}{s}{s}", .{ q, what, q, expecting, w, wanted, w });
        return error.Syntax;
    }

    // ---- names
    fn push(self: *Parser, name: []const u8, kind: @FieldType(Scope, "kind")) void {
        self.scope = create(Scope{ .up = self.scope, .name = name, .kind = kind });
    }
    const Found = struct { steps: usize, scope: *Scope };
    fn find(self: *Parser, name: []const u8, comptime what: enum { variable, call, label }, args: usize) ?Found {
        var s = self.scope;
        var n: usize = 0;
        while (s) |x| : (s = x.up) {
            const fits = switch (x.kind) {
                .variable => what == .variable or what == .call and args == 0,
                .closure => what == .call and args == 0,
                .label => what == .label,
                .def => |d| what == .call and args == d.params,
            };
            // a `$x` of a pattern is no function; a parameter `$x` is one as well
            if (fits and u.same(x.name, name) and !(what == .call and x.kind == .variable)) return .{ .steps = n, .scope = x };
            if (what == .call and args == 0 and x.kind == .variable and x.name.len > 0 and x.name[0] == '$' and u.same(x.name[1..], name)) return .{ .steps = n, .scope = x };
            if (what == .variable and x.kind == .variable and x.name.len > 0 and x.name[0] == '$' and u.same(x.name[1..], name)) return .{ .steps = n, .scope = x };
            n += 1;
        }
        return null;
    }
    fn node(_: *Parser, k: Kind) *Node {
        const single = switch (k) {
            .identity, .constant, .format, .array, .variable, .modify => true,
            .index => |x| x.of.single and x.key.single,
            .slice => |x| x.of.single and (x.from == null or x.from.?.single) and (x.to == null or x.to.?.single),
            .text => |x| for (x.parts) |p| {
                if (!p.single) break false;
            } else true,
            .object => |l| for (l) |e| {
                if (!e[0].single or !e[1].single) break false;
            } else true,
            .neg => |x| x.single,
            .pipe, .both, .either, .alternative => |x| x[0].single and x[1].single,
            .binary => |x| x.a.single and x.b.single,
            .assign => |x| x.from.single,
            .arith => |x| x.from.single,
            .cond => |x| x.c.single and x.yes.single and (x.no == null or x.no.?.single),
            .reduce => |x| x.init.single,
            .define => |x| x.rest.single,
            .native => |x| for (x.args) |p| {
                if (!p.single) break false;
            } else true,
            .special => |x| switch (x.what) {
                .@"error", .input, .debug, .halt, .builtins, .input_line_number => true,
                .getpath, .error_with => x.args[0].single,
                else => false,
            },
            else => false,
        };
        return create(Node{ .k = k, .single = single });
    }
    fn constant(self: *Parser, v: Value) *Node {
        return self.node(.{ .constant = v });
    }
    fn list(comptime T: type, items: []const T) []const T {
        return u.alloc.dupe(T, items) catch @panic("out of memory");
    }
    fn call(self: *Parser, name: []const u8, args: []const *Node, at: usize) *Node {
        if (self.find(name, .call, args.len)) |f| switch (f.scope.kind) {
            .variable => return self.node(.{ .variable = f.steps }),
            .closure => return self.node(.{ .closure = f.steps }),
            .def => |d| return self.node(.{ .call = .{ .steps = f.steps, .home = d.home, .args = args } }),
            .label => {},
        };
        const specials = [_]struct { []const u8, usize, Special }{
            .{ "empty", 0, .empty },     .{ "error", 0, .@"error" }, .{ "error", 1, .error_with }, .{ "path", 1, .path },         .{ "select", 1, .select },                       .{ "limit", 2, .limit },
            .{ "skip", 2, .skip },       .{ "first", 1, .first },    .{ "last", 1, .last },        .{ "input", 0, .input },       .{ "getpath", 1, .getpath },                     .{ "range", 3, .range },
            .{ "recurse", 0, .recurse }, .{ "debug", 0, .debug },    .{ "halt", 0, .halt },        .{ "builtins", 0, .builtins }, .{ "input_line_number", 0, .input_line_number },
        };
        for (specials) |s| if (s[1] == args.len and u.same(s[0], name)) return self.node(.{ .special = .{ .what = s[2], .args = args } });
        if (library.natives(name, args.len)) |k| return self.node(.{ .native = .{ .index = k, .args = args } });
        if (prelude(name, args.len)) |home| return self.node(.{ .call = .{ .steps = 0, .home = home, .args = args } });
        self.show(at, name.len, "{s}/{d} is not defined", .{ name, args.len });
        return self.constant(.null);
    }

    // ---- expressions, from the loosest to the tightest
    fn pipe(self: *Parser) Error!*Node {
        if (self.is("def")) {
            const saved = self.scope;
            defer self.scope = saved;
            const def = try self.define();
            const rest = try self.pipe();
            return self.node(.{ .define = .{ .def = def, .rest = rest } });
        }
        const a = try self.comma();
        if (!self.eat("|")) return a;
        return self.node(.{ .pipe = .{ a, try self.pipe() } });
    }
    /// def name(params): body;   The name stays defined afterwards.
    fn define(self: *Parser) Error!*Def {
        self.next();
        if (self.t.kind != .word or isKeyword(self.t.text) and !u.same(self.t.text, "__loc__")) return self.unexpected("IDENT");
        const def = create(Def{ .name = self.t.text, .params = &.{} });
        self.next();
        var params = u.Vec(Param).init(u.alloc);
        if (self.eat("(")) while (true) {
            if (self.t.kind != .word and self.t.kind != .variable) return self.unexpected("IDENT or BINDING");
            params.push(.{ .name = self.t.text, .variable = self.t.kind == .variable });
            self.next();
            if (self.eat(")")) break;
            try self.expect(";");
        };
        def.params = params.items;
        try self.expect(":");
        self.push(def.name, .{ .def = .{ .params = params.items.len, .home = null } });
        const outer = self.scope;
        for (params.items) |p| self.push(if (p.variable) std.mem.concat(u.alloc, u8, &.{ "$", p.name }) catch "" else p.name, if (p.variable) .variable else .closure);
        def.body = try self.pipe();
        self.scope = outer;
        if (!self.eat(";")) return self.unexpected(";");
        return def;
    }
    fn comma(self: *Parser) Error!*Node {
        var a = try self.alternative();
        while (self.eat(",")) a = self.node(.{ .comma = .{ a, try self.alternative() } });
        return a;
    }
    fn alternative(self: *Parser) Error!*Node {
        const a = try self.assignment();
        if (!self.eat("//")) return a;
        return self.node(.{ .alternative = .{ a, try self.alternative() } });
    }
    fn assignment(self: *Parser) Error!*Node {
        const a = try self.disjunction();
        const ops = [_]struct { []const u8, ?Op }{ .{ "=", null }, .{ "|=", null }, .{ "//=", null }, .{ "+=", .add }, .{ "-=", .sub }, .{ "*=", .mul }, .{ "/=", .div }, .{ "%=", .mod } };
        for (ops, 0..) |o, k| if (self.is(o[0])) {
            self.next();
            const b = try self.disjunction();
            for (ops) |again| if (self.is(again[0])) return self.unexpected("");
            return self.node(switch (k) {
                0 => .{ .assign = .{ .to = a, .from = b } },
                1 => .{ .modify = .{ .to = a, .f = b } },
                else => .{ .arith = .{ .op = o[1], .to = a, .from = b } },
            });
        };
        return a;
    }
    fn disjunction(self: *Parser) Error!*Node {
        var a = try self.conjunction();
        while (self.eat("or")) a = self.node(.{ .either = .{ a, try self.conjunction() } });
        return a;
    }
    fn conjunction(self: *Parser) Error!*Node {
        var a = try self.comparison();
        while (self.eat("and")) a = self.node(.{ .both = .{ a, try self.comparison() } });
        return a;
    }
    fn comparison(self: *Parser) Error!*Node {
        const a = try self.sum();
        const ops = [_]struct { []const u8, Op }{ .{ "==", .eq }, .{ "!=", .ne }, .{ "<=", .le }, .{ ">=", .ge }, .{ "<", .lt }, .{ ">", .gt } };
        for (ops) |o| if (self.eat(o[0])) {
            const b = try self.sum();
            for (ops) |again| if (self.is(again[0])) return self.unexpected("");
            return self.node(.{ .binary = .{ .op = o[1], .a = a, .b = b } });
        };
        return a;
    }
    fn sum(self: *Parser) Error!*Node {
        var a = try self.product();
        while (true) {
            const op: Op = if (self.is("+")) .add else if (self.is("-")) .sub else return a;
            self.next();
            a = self.node(.{ .binary = .{ .op = op, .a = a, .b = try self.product() } });
        }
    }
    fn product(self: *Parser) Error!*Node {
        var a = try self.postfix(true);
        while (true) {
            const op: Op = if (self.is("*")) .mul else if (self.is("/")) .div else if (self.is("%")) .mod else return a;
            self.next();
            const b = try self.postfix(true);
            a = self.node(.{ .binary = .{ .op = op, .a = a, .b = b } });
        }
    }
    fn index(self: *Parser, of: *Node, key: *Node) *Node {
        return self.node(.{ .index = .{ .of = of, .key = key } });
    }
    fn literal(self: *Parser, s: []const u8) *Node {
        return self.constant(.{ .str = s });
    }
    /// A term with what follows it: .a [1] ? and `as` patterns.
    fn postfix(self: *Parser, with_as: bool) Error!*Node {
        if (self.is("try")) {
            self.next();
            const body = try self.postfix(false);
            const handler: ?*Node = if (self.eat("catch")) try self.postfix(false) else null;
            return self.node(.{ .attempt = .{ .body = body, .handler = handler } });
        }
        if (self.is("label")) {
            self.next();
            if (self.t.kind != .variable) return self.unexpected("BINDING");
            const saved = self.scope;
            defer self.scope = saved;
            self.push(self.t.text, .label);
            self.next();
            try self.expect("|");
            return self.node(.{ .label = try self.pipe() });
        }
        var a = try self.term();
        while (true) {
            if (self.t.kind == .field) {
                a = self.index(a, self.literal(self.t.text));
                self.next();
            } else if (self.is(".")) {
                self.next();
                if (self.t.kind == .quote or self.t.kind == .format) a = self.index(a, try self.string()) else if (!self.is("[")) return self.unexpected("FORMAT or QQSTRING_START or '['");
            } else if (self.is("[")) {
                a = try self.bracket(a);
            } else if (self.eat("?")) {
                a = self.node(.{ .attempt = .{ .body = a, .handler = null } });
            } else if (with_as and self.is("as")) {
                self.next();
                const saved = self.scope;
                defer self.scope = saved;
                const to = try self.patterns();
                try self.expect("|");
                return self.node(.{ .bind = .{ .from = a, .to = to, .body = try self.pipe() } });
            } else return a;
        }
    }
    fn bracket(self: *Parser, a: *Node) Error!*Node {
        self.next();
        if (self.eat("]")) return self.node(.{ .iterate = a });
        if (self.eat(":")) {
            const to = try self.pipe();
            try self.expect("]");
            return self.node(.{ .slice = .{ .of = a, .from = null, .to = to } });
        }
        const key = try self.pipe();
        if (self.eat("]")) return self.index(a, key);
        try self.expect(":");
        if (self.eat("]")) return self.node(.{ .slice = .{ .of = a, .from = key, .to = null } });
        const to = try self.pipe();
        try self.expect("]");
        return self.node(.{ .slice = .{ .of = a, .from = key, .to = to } });
    }
    fn args_(self: *Parser) Error![]const *Node {
        var l = u.Vec(*Node).init(u.alloc);
        if (self.eat("(")) while (true) {
            l.push(try self.pipe());
            if (self.eat(")")) break;
            try self.expect(";");
        };
        return l.items;
    }
    fn location(self: *Parser) Value {
        val.permanent = true;
        defer val.permanent = false;
        const o = val.object();
        o.put("file", .{ .str = self.name });
        o.put("line", Value.int(std.mem.count(u8, self.text[0..self.t.at], "\n") + 1));
        return .{ .obj = o };
    }
    fn variable(self: *Parser) *Node {
        const t = self.t;
        defer self.next();
        if (u.same(t.text, "__loc__")) return self.constant(self.location());
        if (self.find(t.text, .variable, 0)) |f| return self.node(.{ .variable = f.steps });
        if (globals.get(t.text)) |v| return self.constant(v);
        self.show(t.at, t.len, "${s} is not defined", .{t.text});
        return self.constant(.null);
    }
    fn term(self: *Parser) Error!*Node {
        if (self.eat("-")) {
            const x = try self.postfix(false);
            if (x.k == .constant and x.k.constant.isNumber()) {
                val.permanent = true;
                defer val.permanent = false;
                return self.constant(val.negated(x.k.constant));
            }
            return self.node(.{ .neg = x });
        }
        const t = self.t;
        switch (t.kind) {
            .number => {
                self.next();
                val.permanent = true;
                defer val.permanent = false;
                return self.constant(val.number(t.text) orelse .null);
            },
            .quote => return self.string(),
            .format => {
                self.next();
                if (self.t.kind == .quote) {
                    self.before = t;
                    return self.quoted(t.text);
                }
                return self.node(.{ .format = t.text });
            },
            .field => {
                self.next();
                return self.index(self.node(.identity), self.literal(t.text));
            },
            .variable => return self.variable(),
            .sign => {
                if (self.eat("..")) return self.node(.{ .special = .{ .what = .recurse, .args = &.{} } });
                if (self.eat(".")) return if (self.t.kind == .quote or self.t.kind == .format) self.index(self.node(.identity), try self.string()) else self.node(.identity);
                if (self.eat("(")) {
                    const a = try self.pipe();
                    try self.expect(")");
                    return a;
                }
                if (self.eat("[")) {
                    if (self.eat("]")) return self.node(.{ .array = null });
                    const a = try self.pipe();
                    try self.expect("]");
                    return self.node(.{ .array = a });
                }
                if (self.is("{")) return self.object();
                return self.unexpected("");
            },
            .word => {},
            else => return self.unexpected(""),
        }
        if (self.eat("if")) return self.condition();
        if (self.is("reduce") or self.is("foreach")) {
            const each = self.is("foreach");
            self.next();
            const from = try self.postfix(false);
            try self.expect("as");
            const saved = self.scope;
            const to = try self.patterns();
            const inner = self.scope;
            try self.expect("(");
            self.scope = saved;
            const begin = try self.pipe();
            self.scope = inner;
            defer self.scope = saved;
            try self.expect(";");
            const update = try self.pipe();
            const extract: ?*Node = if (each and self.eat(";")) try self.pipe() else null;
            try self.expect(")");
            return self.node(if (each) .{ .foreach = .{ .from = from, .to = to, .init = begin, .update = update, .extract = extract } } else .{ .reduce = .{ .from = from, .to = to, .init = begin, .update = update } });
        }
        if (self.is("break")) {
            self.next();
            if (self.t.kind != .variable) return self.unexpected("BINDING");
            const label = self.t;
            self.next();
            const f = self.find(label.text, .label, 0) orelse {
                self.show(t.at, label.at + label.len - t.at, "$*label-{s} is not defined", .{label.text});
                return self.constant(.null);
            };
            return self.node(.{ .leave = f.steps });
        }
        if (self.is("def")) return self.pipe();
        if (isKeyword(t.text)) return self.unexpected("");
        self.next();
        const args = try self.args_();
        if (args.len == 0) {
            const words = [_]struct { []const u8, Value }{ .{ "null", .null }, .{ "true", .true }, .{ "false", .false } };
            for (words) |w| if (u.same(w[0], t.text) and self.find(t.text, .call, 0) == null) return self.constant(w[1]);
        }
        return self.call(t.text, args, t.at);
    }
    fn condition(self: *Parser) Error!*Node {
        const c = try self.pipe();
        try self.expect("then");
        const yes = try self.pipe();
        var no: ?*Node = null;
        if (self.eat("elif")) no = try self.condition() else {
            if (self.eat("else")) no = try self.pipe();
            try self.expect("end");
        }
        return self.node(.{ .cond = .{ .c = c, .yes = yes, .no = no } });
    }
    fn object(self: *Parser) Error!*Node {
        self.next();
        var l = u.Vec([2]*Node).init(u.alloc);
        while (!self.eat("}")) {
            const t = self.t;
            var key: *Node = undefined;
            var value: ?*Node = null;
            switch (t.kind) {
                .variable => {
                    key = self.literal(t.text);
                    value = self.variable();
                },
                .word => {
                    key = self.literal(t.text);
                    self.next();
                },
                .quote, .format => key = try self.string(),
                else => {
                    if (!self.eat("(")) return self.unexpected("");
                    const at = self.t.at;
                    key = try self.pipe();
                    if (key.k == .constant and key.k.constant != .str) {
                        var b = u.Vec(u8).init(u.alloc);
                        val.dump(&b, key.k.constant, .{});
                        self.show(at, 1, "Cannot use {s} ({s}) as object key", .{ key.k.constant.kind(), b.items });
                    }
                    try self.expect(")");
                    if (!self.is(":")) return self.unexpected(":");
                },
            }
            if (self.eat(":")) value = try self.member();
            l.push(.{ key, value orelse self.index(self.node(.identity), key) });
            if (self.eat("}")) break;
            if (!self.eat(",")) return self.unexpected("}");
            if (self.is("}")) return self.unexpected("");
        }
        return self.node(.{ .object = l.items });
    }
    /// The value of an object: everything but a comma.
    fn member(self: *Parser) Error!*Node {
        const a = try self.alternative();
        if (!self.eat("|")) return a;
        return self.node(.{ .pipe = .{ a, try self.member() } });
    }
    fn string(self: *Parser) Error!*Node {
        if (self.t.kind != .format) return self.quoted(null);
        const f = self.t.text;
        self.next();
        if (self.t.kind != .quote) return self.unexpected("QQSTRING_START");
        return self.quoted(f);
    }
    fn quoted(self: *Parser, format: ?[]const u8) Error!*Node {
        // self.i is right behind the quote
        const t = self.text;
        var parts = u.Vec(*Node).init(u.alloc);
        var plain = u.Vec(u8).init(u.alloc);
        const start = self.i;
        while (true) {
            if (self.i >= t.len) {
                self.show(@min(start, t.len - 1), t.len - start, "syntax error, unexpected end of file, expecting QQSTRING_TEXT or QQSTRING_INTERP_START or QQSTRING_END", .{});
                return error.Syntax;
            }
            const c = t[self.i];
            if (c == '"') {
                self.i += 1;
                break;
            }
            if (c != '\\') {
                plain.push(c);
                self.i += 1;
                continue;
            }
            if (self.i + 1 < t.len and t[self.i + 1] == '(') {
                if (plain.items.len > 0) {
                    parts.push(self.literal(val.valid(list(u8, plain.items))));
                    plain.items.len = 0;
                }
                self.i += 2;
                self.next();
                const e = try self.pipe();
                if (!self.is(")")) return self.unexpected("QQSTRING_INTERP_END");
                // the text goes on right behind the parenthesis: do not look for a word
                parts.push(self.node(.{ .text = .{ .format = format orelse "text", .parts = &.{} } }));
                parts.items[parts.items.len - 1] = self.node(.{ .pipe = .{ e, self.node(.{ .format = format orelse "text" }) } });
                self.i = self.t.at + 1;
                continue;
            }
            const from = self.i;
            var n: usize = 2;
            if (self.i + 1 < t.len and t[self.i + 1] == 'u') {
                while (n < 6 and self.i + n < t.len and std.ascii.isHex(t[self.i + n])) n += 1;
                if (n == 6 and std.mem.startsWith(u8, t[self.i + 6 ..], "\\u") and (t[self.i + 2] | 32) == 'd') {
                    n = 8;
                    while (n < 12 and self.i + n < t.len and std.ascii.isHex(t[self.i + n])) n += 1;
                }
            }
            self.i = @min(t.len, self.i + n);
            var p = val.Parser.init();
            defer p.deinit();
            const one = std.mem.concat(u.alloc, u8, &.{ "\"", t[from..self.i], "\"" }) catch "";
            var pos: usize = 0;
            val.permanent = true;
            defer val.permanent = false;
            switch (p.feed(one, &pos)) {
                .value => |v| plain.pushSlice(v.str),
                else => self.show(from, self.i - from, "{s} at line 1, column {d} (while parsing '{s}')", .{ if (p.problem.len > 0) p.problem else "Unfinished string", p.column, one }),
            }
        }
        self.next();
        if (parts.items.len == 0) return self.constant(.{ .str = val.valid(list(u8, plain.items)) });
        if (plain.items.len > 0) parts.push(self.literal(val.valid(list(u8, plain.items))));
        return self.node(.{ .text = .{ .format = format, .parts = parts.items } });
    }

    // ---- patterns
    fn patterns(self: *Parser) Error!Patterns {
        var l = u.Vec(*Pattern).init(u.alloc);
        var names = u.Vec([]const u8).init(u.alloc);
        while (true) {
            l.push(try self.pattern(&names));
            if (!self.eat("?//")) break;
        }
        for (names.items) |n| self.push(n, .variable);
        return .{ .list = l.items, .count = names.items.len };
    }
    fn declare(names: *u.Vec([]const u8), n: []const u8) usize {
        for (names.items, 0..) |x, k| if (u.same(x, n)) return k;
        names.push(n);
        return names.items.len - 1;
    }
    fn pattern(self: *Parser, names: *u.Vec([]const u8)) Error!*Pattern {
        if (self.t.kind == .variable) {
            defer self.next();
            return create(Pattern{ .variable = declare(names, self.t.text) });
        }
        if (self.eat("[")) {
            var l = u.Vec(*Pattern).init(u.alloc);
            while (true) {
                l.push(try self.pattern(names));
                if (self.eat("]")) break;
                try self.expect(",");
            }
            return create(Pattern{ .array = l.items });
        }
        if (!self.eat("{")) return self.unexpected("BINDING or '[' or '{'");
        var l = u.Vec(Pattern.Field).init(u.alloc);
        while (true) {
            var f = Pattern.Field{ .key = undefined, .variable = null, .sub = null };
            switch (self.t.kind) {
                .variable => {
                    f.key = self.literal(self.t.text);
                    f.variable = declare(names, self.t.text);
                    self.next();
                },
                .word => {
                    f.key = self.literal(self.t.text);
                    self.next();
                },
                .quote, .format => f.key = try self.string(),
                else => {
                    if (!self.eat("(")) return self.unexpected("");
                    f.key = try self.pipe();
                    try self.expect(")");
                },
            }
            if (self.eat(":")) f.sub = try self.pattern(names) else if (f.variable == null) return self.unexpected(":");
            l.push(f);
            if (self.eat("}")) break;
            try self.expect(",");
        }
        return create(Pattern{ .object = l.items });
    }

    // ---- modules
    /// import, include and definitions; `env` grows with the scope.
    fn head(self: *Parser, env: *?*Env, meta: *Value, defs: *u.Vec(*Def), deps: *val.Arr, no_load: bool) Error!void {
        if (self.eat("module")) {
            const m = try self.term();
            meta.* = library.constant(m) orelse .null;
            if (meta.* != .obj) {
                self.show(self.before.at, 1, "Module metadata must be an object", .{});
                return error.Syntax;
            }
            try self.expect(";");
        }
        while (self.is("import") or self.is("include")) {
            const import = self.is("import");
            const at = self.t.at;
            self.next();
            if (self.t.kind != .quote) return self.unexpected("QQSTRING_START");
            const path = try self.quoted(null);
            if (path.k != .constant) {
                self.show(at, 1, "Import path must be constant", .{});
                return error.Syntax;
            }
            var as: []const u8 = "";
            var data = false;
            if (import) {
                try self.expect("as");
                if (self.t.kind != .word and self.t.kind != .variable) return self.unexpected("IDENT or BINDING");
                data = self.t.kind == .variable;
                as = self.t.text;
                self.next();
            }
            var where: ?[]const u8 = null;
            const dep = val.object();
            if (self.is("{")) {
                const m = library.constant(try self.object()) orelse .null;
                if (m == .obj) {
                    for (m.obj.items()) |e| dep.put(e.key, e.val);
                    if (m.obj.get("search")) |s| if (s == .str) {
                        where = s.str;
                    };
                }
            }
            try self.expect(";");
            if (import) dep.put("as", .{ .str = as });
            dep.put("is_data", Value.of(data));
            dep.put("relpath", path.k.constant);
            deps.push(.{ .obj = dep });
            if (no_load) continue;
            const file = locate(path.k.constant.str, where, self.dir, data) orelse {
                failed += 1;
                u.errf("jq: error: module not found: {s}\n\n", .{path.k.constant.str});
                return error.Syntax;
            };
            if (data) {
                const v = readData(file) orelse return error.Syntax;
                const both = [_][]const u8{ as, std.mem.concat(u.alloc, u8, &.{ as, "::", as }) catch "" };
                for (both) |n| {
                    self.push(n, .variable);
                    env.* = create(Env{ .up = env.*, .u = .{ .value = v } });
                }
                continue;
            }
            const m = load(file) orelse return error.Syntax;
            // all definitions of the module, under their new names
            var e = m.env;
            var found = u.Vec(*Env).init(u.alloc);
            for (0..m.defs.len) |_| {
                found.push(e.?);
                e = @constCast(e.?.up);
            }
            std.mem.reverse(*Env, found.items);
            for (found.items) |home| {
                const d = home.u.def.def;
                self.push(if (import) std.mem.concat(u.alloc, u8, &.{ as, "::", d.name }) catch "" else d.name, .{ .def = .{ .params = d.params.len, .home = home } });
                env.* = create(Env{ .up = env.*, .u = .{ .def = .{ .def = d, .home = home } } });
            }
        }
        while (self.is("def")) {
            const d = try self.define();
            defs.push(d);
            env.* = create(Env{ .up = env.*, .u = .{ .def = .{ .def = d, .home = null } } });
        }
    }
};
fn exists(path: []const u8) bool {
    const st = u.stat(path, true) orelse return false;
    return st.mode & std.os.linux.S.IFMT != std.os.linux.S.IFDIR;
}
fn locate(path: []const u8, where: ?[]const u8, dir: []const u8, data: bool) ?[]const u8 {
    const ext: []const u8 = if (data) ".json" else ".jq";
    var dirs = u.Vec([]const u8).init(u.alloc);
    if (where) |w| dirs.push(if (std.fs.path.isAbsolute(w)) w else u.joinPath(dir, w));
    dirs.push("."); // as jq does, before the search path
    dirs.pushSlice(search);
    for (dirs.items) |d_in| {
        var d = d_in;
        if (std.mem.startsWith(u8, d, "~/")) d = u.joinPath(u.getEnv("HOME") orelse "/", d[2..]);
        if (std.mem.startsWith(u8, d, "$ORIGIN/")) d = u.joinPath(u.dirname(u.selfExe()), d[8..]);
        const plain = std.mem.concat(u.alloc, u8, &.{ d, "/", path, ext }) catch "";
        if (exists(plain)) return plain;
        const inside = std.mem.concat(u.alloc, u8, &.{ d, "/", path, "/", u.basename(path), ext }) catch "";
        if (exists(inside)) return inside;
    }
    return null;
}
pub fn readFile(path: []const u8) ?[]const u8 {
    var f = u.File.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return null;
    defer f.close();
    var all = u.Vec(u8).init(u.alloc);
    while (true) {
        all.reserve(1 << 16);
        const n = f.read(all.items.ptr[all.items.len .. all.items.len + (1 << 16)]);
        if (n == 0) break;
        all.items.len += n;
    }
    return all.items;
}
/// All values of a file as an array, that outlives the input.
pub fn readData(path: []const u8) ?Value {
    const text = readFile(path) orelse return null;
    val.permanent = true;
    defer val.permanent = false;
    return .{ .arr = readAll(text) orelse return null };
}
/// Set when readAll fails.
pub var data_problem: []const u8 = "";
pub fn readAll(text: []const u8) ?*val.Arr {
    var p = val.Parser.init();
    defer p.deinit();
    const a = val.array(4);
    var pos: usize = 0;
    while (true) switch (p.feed(text, &pos)) {
        .value => |v| a.push(v),
        .more => break,
        .broken => {
            data_problem = u.allocPrint(u.alloc, "{s} at line {d}, column {d}", .{ p.problem, p.line, p.column }) catch "";
            return null;
        },
    };
    if (p.end() catch {
        data_problem = u.allocPrint(u.alloc, "{s} at EOF at line {d}, column {d}", .{ p.problem, p.line, p.column }) catch "";
        return null;
    }) |v| a.push(v);
    return a;
}
fn load(file: []const u8) ?*Module {
    if (modules.get(file)) |m| return m;
    const text = readFile(file) orelse return null;
    var p = Parser{ .text = text, .name = file, .dir = u.dirname(file) };
    var env: ?*Env = null;
    var meta: Value = .null;
    var defs = u.Vec(*Def).init(u.alloc);
    p.next();
    val.permanent = true;
    const deps = val.array(0);
    val.permanent = false;
    p.head(&env, &meta, &defs, deps, false) catch return null;
    if (p.t.kind != .end) {
        _ = p.unexpected("end of file") catch {};
        return null;
    }
    const m = create(Module{ .env = env, .scope = p.scope, .meta = meta, .defs = defs.items });
    modules.put(file, m) catch @panic("out of memory");
    return m;
}
/// For `modulemeta`.
pub fn metadata(name: []const u8) ?Value {
    const file = locate(name, null, ".", false) orelse return null;
    const text = readFile(file) orelse return null;
    var p = Parser{ .text = text, .name = file, .dir = u.dirname(file) };
    var env: ?*Env = null;
    var meta: Value = .null;
    var defs = u.Vec(*Def).init(u.alloc);
    p.next();
    const deps = val.array(0);
    p.head(&env, &meta, &defs, deps, true) catch return null;
    const o = val.object();
    if (meta == .obj) for (meta.obj.items()) |e| o.put(e.key, e.val);
    o.put("deps", .{ .arr = deps });
    const names = val.array(defs.items.len);
    for (defs.items) |d| names.push(.{ .str = u.allocPrint(u.alloc, "{s}/{d}", .{ d.name, d.params.len }) catch "" });
    o.put("defs", .{ .arr = names });
    return .{ .obj = o };
}

const library_text = @embedFile("jq_prelude.jq");
/// The definition of a library function that is written in jq.
fn prelude(name: []const u8, count: usize) ?*Env {
    var kb: [80]u8 = undefined;
    const key = u.bufPrint(&kb, "{s}/{d}", .{ name, count }) catch return null;
    if (ready.get(key)) |e| return e;
    var it = std.mem.tokenizeScalar(u8, library_text, '\n');
    while (it.next()) |line| {
        const rest = line[4..];
        if (!std.mem.startsWith(u8, rest, name)) continue;
        const c = rest[name.len];
        if (c != ':' and c != '(') continue;
        const params = if (c == ':') 0 else std.mem.count(u8, rest[0..std.mem.indexOfScalar(u8, rest, ')').?], ";") + 1;
        if (params != count) continue;
        const env = create(Env{ .up = null, .u = .{ .def = .{ .def = undefined, .home = null } } });
        ready.put(u.alloc.dupe(u8, key) catch "", env) catch @panic("out of memory");
        var p = Parser{ .text = line, .name = "<builtin>" };
        p.next();
        env.u.def.def = p.define() catch return null;
        return env;
    }
    return null;
}
pub fn eachPrelude(o: *val.Arr) void {
    var it = std.mem.tokenizeScalar(u8, library_text, '\n');
    while (it.next()) |line| {
        const rest = line[4..];
        const end = std.mem.indexOfAny(u8, rest, ":(").?;
        const params = if (rest[end] == ':') 0 else std.mem.count(u8, rest[0..std.mem.indexOfScalar(u8, rest, ')').?], ";") + 1;
        o.push(.{ .str = u.allocPrint(u.alloc, "{s}/{d}", .{ rest[0..end], params }) catch "" });
    }
}

pub const Program = struct { node: *Node, env: ?*Env };
/// null: the messages have been printed.
pub fn compile(text: []const u8, home: ?[]const u8) ?Program {
    var env: ?*Env = null;
    var p = Parser{ .text = text };
    if (home) |file| if (load(file)) |m| { // ~/.jq
        p.scope = m.scope;
        env = m.env;
    };
    var meta: Value = .null;
    var defs = u.Vec(*Def).init(u.alloc);
    val.permanent = true;
    const deps = val.array(0);
    val.permanent = false;
    p.next();
    const node = body: {
        p.head(&env, &meta, &defs, deps, false) catch break :body null;
        if (p.t.kind == .end) break :body create(Node{ .k = .identity, .single = true });
        const n = p.pipe() catch break :body null;
        if (p.t.kind != .end) {
            _ = p.unexpected("end of file") catch {};
            break :body null;
        }
        break :body n;
    };
    if (failed > 0 or node == null) {
        u.errf("jq: {d} compile error{s}\n", .{ failed, @as([]const u8, if (failed == 1) "" else "s") });
        return null;
    }
    return .{ .node = node.?, .env = env };
}
