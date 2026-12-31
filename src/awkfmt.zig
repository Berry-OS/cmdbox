// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// awkfmt.zig - awk programs written out again: --pretty-print, and --profile with how often each
// statement ran.  Comments are not kept.
const std = @import("std");
const u = @import("util.zig");
const awk = @import("awk.zig");
const Node = awk.Node;

const Printer = struct {
    out: *u.Vec(u8),
    counts: bool,

    fn put(self: *Printer, s: []const u8) void {
        self.out.pushSlice(s);
    }
    fn line(self: *Printer, depth: usize, count: u32) void {
        if (self.counts) {
            var b: [24]u8 = undefined;
            self.put(if (count > 0) u.bufPrint(&b, "{d:>6}  ", .{count}) catch "" else "\t");
        }
        for (0..depth) |_| self.put("\t");
    }
    fn list(self: *Printer, items: []const *Node) void {
        for (items, 0..) |e, i| {
            if (i > 0) self.put(", ");
            self.expr(e);
        }
    }
    fn regex(self: *Printer, s: []const u8) void {
        self.put("/");
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                self.put(s[i .. i + 2]);
                i += 1;
                continue;
            }
            if (s[i] == '/') self.put("\\");
            self.out.push(s[i]);
        }
        self.put("/");
    }
    fn binary(self: *Printer, a: *Node, op: []const u8, b: *Node) void {
        self.expr(a);
        self.put(" ");
        self.put(op);
        self.put(" ");
        self.expr(b);
    }
    fn call(self: *Printer, name: []const u8, args: []const *Node) void {
        self.put(name);
        self.put("(");
        self.list(args);
        self.put(")");
    }
    fn expr(self: *Printer, n: *Node) void {
        switch (n.tag) {
            .num => self.put(n.text),
            .str => quote(self.out, n.s),
            .regex => self.regex(n.s),
            .trx => {
                self.put("@");
                self.regex(n.s);
            },
            .gvar, .lvar => self.put(n.s),
            .field => {
                self.put("$");
                self.expr(n.a.?);
            },
            .index, .symelem => {
                self.expr(n.a.?);
                self.put("[");
                self.list(n.list);
                self.put("]");
            },
            .assign => {
                const op = [_]u8{ n.op, '=' };
                self.binary(n.a.?, if (n.op == 0) "=" else &op, n.b.?);
            },
            .cond => {
                self.binary(n.a.?, "?", n.b.?);
                self.put(" : ");
                self.expr(n.c.?);
            },
            .lor => self.binary(n.a.?, "||", n.b.?),
            .land => self.binary(n.a.?, "&&", n.b.?),
            .match => self.binary(n.a.?, "~", n.b.?),
            .nmatch => self.binary(n.a.?, "!~", n.b.?),
            .cmp => self.binary(n.a.?, switch (n.op) {
                '<' => "<",
                'l' => "<=",
                '>' => ">",
                'g' => ">=",
                '=' => "==",
                else => "!=",
            }, n.b.?),
            .in_ => {
                if (n.list.len > 1) self.put("(");
                self.list(n.list);
                if (n.list.len > 1) self.put(")");
                self.put(" in ");
                self.expr(n.a.?);
            },
            .concat => {
                self.expr(n.a.?);
                self.put(" ");
                self.expr(n.b.?);
            },
            .arith => {
                const op = [_]u8{n.op};
                self.binary(n.a.?, &op, n.b.?);
            },
            .neg, .pos => {
                self.put(if (n.tag == .neg) "-" else "+");
                const twice = n.a.?.tag == .neg or n.a.?.tag == .pos or n.a.?.tag == .preinc or n.a.?.tag == .predec;
                if (twice) self.put("(");
                self.expr(n.a.?);
                if (twice) self.put(")");
            },
            .not => {
                self.put("! ");
                self.expr(n.a.?);
            },
            .preinc, .predec => {
                self.put(if (n.tag == .preinc) "++" else "--");
                self.expr(n.a.?);
            },
            .postinc, .postdec => {
                self.expr(n.a.?);
                self.put(if (n.tag == .postinc) "++" else "--");
            },
            .builtin => {
                if (n.list.len == 0 and std.mem.eql(u8, n.s, "length")) self.put("length($0)") else self.call(n.s, n.list);
            },
            .call, .ext => self.call(n.s, n.list),
            .icall => {
                self.put("@");
                self.expr(n.a.?);
                self.call("", n.list);
            },
            .getline => {
                if (n.op == '|' or n.op == '&') {
                    self.expr(n.b.?);
                    self.put(if (n.op == '|') " | " else " |& ");
                }
                self.put("getline");
                if (n.a) |v| {
                    self.put(" ");
                    self.expr(v);
                }
                if (n.op == '<') {
                    self.put(" < ");
                    self.expr(n.b.?);
                }
            },
            .group => {
                self.put("(");
                self.expr(n.a.?);
                self.put(")");
            },
            else => {},
        }
    }
    fn body(self: *Printer, n: *Node, depth: usize) void {
        if (n.tag == .s_block) {
            for (n.list) |s| self.stmt(s, depth);
        } else self.stmt(n, depth);
    }
    /// " {", the statements and "}" without the end of the line
    fn braces(self: *Printer, n: *Node, depth: usize) void {
        self.put(" {\n");
        self.body(n, depth + 1);
        self.line(depth, 0);
        self.put("}");
    }
    fn simple(self: *Printer, n: ?*Node) void {
        if (n) |x| self.expr(if (x.tag == .s_expr) x.a.? else x);
    }
    fn stmt(self: *Printer, n: *Node, depth: usize) void {
        if (n.tag == .s_block) return self.body(n, depth);
        self.line(depth, switch (n.tag) {
            .s_for => n.d.?.count,
            .s_while => n.b.?.count,
            .s_forin => n.c.?.count,
            .s_do => n.a.?.count,
            else => n.count,
        });
        switch (n.tag) {
            .s_expr => self.expr(n.a.?),
            .s_print, .s_printf => {
                self.put(if (n.tag == .s_print) "print" else "printf");
                if (n.list.len > 0) {
                    self.put(if (n.op != 0) "(" else " ");
                    self.list(n.list);
                    if (n.op != 0) self.put(")");
                }
                if (n.op != 0) {
                    self.put(switch (n.op) {
                        '>' => " > ",
                        'a' => " >> ",
                        '|' => " | ",
                        else => " |& ",
                    });
                    self.expr(n.a.?);
                }
            },
            .s_if => {
                var x = n;
                while (true) {
                    self.put("if (");
                    self.expr(x.a.?);
                    self.put(")");
                    self.braces(x.b.?, depth);
                    var e = x.c orelse break;
                    self.put(" else");
                    if (e.tag == .s_block and e.list.len == 1) e = e.list[0];
                    if (e.tag != .s_if) {
                        self.braces(e, depth);
                        break;
                    }
                    self.put(" ");
                    x = e;
                }
            },
            .s_while => {
                self.put("while (");
                self.expr(n.a.?);
                self.put(")");
                self.braces(n.b.?, depth);
            },
            .s_do => {
                self.put("do");
                self.braces(n.a.?, depth);
                self.put(" while (");
                self.expr(n.b.?);
                self.put(")");
            },
            .s_for => {
                self.put("for (");
                self.simple(n.a);
                self.put(";");
                if (n.b != null) self.put(" ");
                self.simple(n.b);
                self.put(";");
                if (n.c != null) self.put(" ");
                self.simple(n.c);
                self.put(")");
                self.braces(n.d.?, depth);
            },
            .s_forin => {
                self.put("for (");
                self.expr(n.a.?);
                self.put(" in ");
                self.expr(n.b.?);
                self.put(")");
                self.braces(n.c.?, depth);
            },
            .s_switch => {
                self.put("switch (");
                self.expr(n.a.?);
                self.put(") {\n");
                for (n.list) |k| {
                    self.line(depth, 0);
                    if (k.a) |label| {
                        self.put("case ");
                        self.expr(label);
                    } else self.put("default");
                    self.put(":\n");
                    for (k.list) |s| self.stmt(s, depth + 1);
                }
                self.line(depth, 0);
                self.put("}");
            },
            .s_next => self.put("next"),
            .s_nextfile => self.put("nextfile"),
            .s_break => self.put("break"),
            .s_continue => self.put("continue"),
            .s_exit, .s_return => {
                self.put(if (n.tag == .s_exit) "exit" else "return");
                if (n.a) |v| {
                    self.put(" ");
                    const wrap = n.tag == .s_return and switch (v.tag) {
                        .arith, .cmp, .match, .nmatch, .lor, .land, .concat, .cond, .in_ => true,
                        else => false,
                    };
                    if (wrap) self.put("(");
                    self.expr(v);
                    if (wrap) self.put(")");
                }
            },
            .s_delete => {
                self.put("delete ");
                self.expr(n.a.?);
                if (n.op == 0) {
                    self.put("[");
                    self.list(n.list);
                    self.put("]");
                }
            },
            else => {},
        }
        self.put("\n");
    }
    fn rules(self: *Printer, it: *awk.Interp, kind: awk.RuleKind, first: *bool) void {
        const title: []const u8 = switch (kind) {
            .begin => "BEGIN",
            .beginfile => "BEGINFILE",
            .main => "",
            .endfile => "ENDFILE",
            .end => "END",
        };
        var head = true;
        for (it.rules.items) |r| {
            if (r.kind != kind) continue;
            if (self.counts) {
                if (head) {
                    self.put("\t# ");
                    self.put(if (kind == .main) "Rule(s)" else title);
                    self.put(if (kind == .main) "\n\n" else " rule(s)\n\n");
                }
                if (!head and kind == .main) self.put("\n");
            } else if (!first.*) self.put("\n");
            head = false;
            first.* = false;
            self.line(0, if (kind == .main) r.tested else 0);
            if (kind == .main) {
                if (r.p1) |p| self.expr(p);
                if (r.p2) |p| {
                    self.put(", ");
                    self.expr(p);
                }
                if (r.p1 != null) self.put(" ");
            } else {
                self.put(title);
                self.put(" ");
            }
            self.put("{");
            if (self.counts and kind == .main and r.ran > 0 and r.p1 != null) {
                var b: [24]u8 = undefined;
                self.put(u.bufPrint(&b, " # {d}", .{r.ran}) catch "");
            }
            self.put("\n");
            if (r.action) |a| self.body(a, 1) else {
                self.line(1, r.ran);
                self.put("print\n");
            }
            self.line(0, 0);
            self.put("}\n");
        }
    }
};
pub fn quote(out: *u.Vec(u8), s: []const u8) void {
    out.push('"');
    for (s) |ch| switch (ch) {
        '"' => out.pushSlice("\\\""),
        '\\' => out.pushSlice("\\\\"),
        '\n' => out.pushSlice("\\n"),
        '\t' => out.pushSlice("\\t"),
        '\r' => out.pushSlice("\\r"),
        7 => out.pushSlice("\\a"),
        8 => out.pushSlice("\\b"),
        11 => out.pushSlice("\\v"),
        12 => out.pushSlice("\\f"),
        ' ', '!', '#'...'[', ']'...'~' => out.push(ch),
        else => {
            const oct = [_]u8{ '\\', '0' + (ch >> 6), '0' + (ch >> 3 & 7), '0' + (ch & 7) };
            out.pushSlice(&oct);
        },
    };
    out.push('"');
}
/// The whole program; `created` is the date for the head of a profile.
pub fn program(it: *awk.Interp, out: *u.Vec(u8), counts: bool, created: []const u8) void {
    var p = Printer{ .out = out, .counts = counts };
    var first = true;
    if (counts) {
        p.put("\t# gawk profile, created ");
        p.put(created);
        p.put("\n\n");
    }
    for ([_]awk.RuleKind{ .begin, .beginfile, .main, .endfile, .end }) |k| p.rules(it, k, &first);
    const names = u.alloc.dupe(awk.Func, it.funcs.items) catch return;
    u.sort(awk.Func, names, {}, struct {
        fn less(_: void, a: awk.Func, b: awk.Func) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    if (counts and names.len > 0) p.put("\n\t# Functions, listed alphabetically\n");
    for (names) |f| {
        if (!first or counts) p.put("\n");
        first = false;
        p.line(0, f.count);
        p.put("function ");
        p.put(f.name);
        p.put("(");
        for (f.params, 0..) |a, i| {
            if (i > 0) p.put(", ");
            p.put(a);
        }
        p.put(")\n");
        p.line(0, 0);
        p.put("{\n");
        if (f.body) |b| p.body(b, 1);
        p.line(0, 0);
        p.put("}\n");
    }
}
