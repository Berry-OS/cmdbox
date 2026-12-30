// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_zprint.zig - commands back to text, laid out like zsh does (functions, which, jobs)
const std = @import("std");
const u = @import("util.zig");
const P = @import("sh_parse.zig");
const Node = P.Node;

const Printer = struct {
    o: *u.Vec(u8),
    indent: usize = 0,
    one_line: bool = false, // for jobs
    pending: u.Vec(*P.HereDoc),

    fn put(p: *Printer, s: []const u8) void {
        p.o.pushSlice(s);
    }
    fn line(p: *Printer) void {
        if (p.pending.items.len > 0) {
            for (p.pending.items) |h| {
                p.put("\n");
                p.put(h.body);
                p.put(h.delim);
            }
            p.pending.items.len = 0;
        }
        if (p.one_line) {
            const t = p.o.items;
            const joins = t.len == 0 or std.mem.endsWith(u8, t, "do") or std.mem.endsWith(u8, t, "then") or std.mem.endsWith(u8, t, "else") or std.mem.endsWith(u8, t, "{") or std.mem.endsWith(u8, t, "(") or std.mem.endsWith(u8, t, ")") or std.mem.endsWith(u8, t, "&");
            return p.put(if (joins) " " else "; ");
        }
        p.o.push('\n');
        p.o.pushN('\t', p.indent);
    }
    /// A keyword on a line of its own.
    fn word(p: *Printer, s: []const u8) void {
        p.line();
        p.put(s);
    }
    fn block(p: *Printer, n: *Node) void {
        p.indent += 1;
        p.line();
        p.command(n);
        p.indent -= 1;
    }
    fn words(p: *Printer, list: []const []const u8) void {
        for (list, 0..) |w, i| {
            if (i > 0) p.put(" ");
            p.put(w);
        }
    }
    fn isAssign(w: []const u8) bool {
        const e = std.mem.indexOfScalar(u8, w, '=') orelse return false;
        return P.Parser.validName(w[0..e]);
    }

    fn command(p: *Printer, n: *Node) void {
        switch (n.kind) {
            .simple => return p.simple(n),
            .list => {
                for (n.children, n.ops, 0..) |x, op, i| {
                    if (i > 0) p.line();
                    p.command(x);
                    if (op == '&') p.put(" &") else if (op == '!') p.put(" &|");
                }
                return;
            },
            .andor => {
                for (n.children, 0..) |x, i| {
                    if (i > 0) p.put(if (n.ops[i - 1] == '&') " && " else " || ");
                    p.command(x);
                }
                return;
            },
            .pipeline => {
                if (n.negate) p.put("! ");
                for (n.children, 0..) |x, i| {
                    if (i > 0) p.put(" | ");
                    p.command(x);
                }
                return;
            },
            .time_ => {
                p.put("time ");
                return p.command(n.children[0]);
            },
            .coproc => {
                p.put("coproc ");
                return p.command(n.children[0]);
            },
            .subshell => {
                p.put("(");
                p.block(n.children[0]);
                p.word(")");
            },
            .group => {
                p.put("{");
                p.block(n.children[0]);
                p.word("}");
            },
            .always => {
                for (n.children, 0..) |x, i| {
                    p.put(if (i == 0) "{" else " always {");
                    p.block(if (x.kind == .group) x.children[0] else x);
                    p.word("}");
                }
            },
            .if_ => {
                var i: usize = 0;
                while (i + 1 < n.children.len) : (i += 2) {
                    if (i > 0) p.line();
                    p.put(if (i == 0) "if " else "elif ");
                    p.command(n.children[i]);
                    p.word("then");
                    p.block(n.children[i + 1]);
                }
                if (i < n.children.len) {
                    p.word("else");
                    p.block(n.children[i]);
                }
                p.word("fi");
            },
            .while_, .until_, .repeat_ => {
                if (n.kind == .repeat_) {
                    p.put("repeat ");
                    p.put(n.words[0]);
                } else {
                    p.put(if (n.kind == .while_) "while " else "until ");
                    p.command(n.children[0]);
                }
                p.loop(n.children[n.children.len - 1]);
            },
            .for_, .select_ => {
                p.put(if (n.kind == .for_) "for " else "select ");
                p.put(n.name);
                if (n.has_in) {
                    p.put(" in ");
                    p.words(n.words);
                }
                p.loop(n.children[0]);
            },
            .for_arith => {
                p.put("for ((");
                for (n.words, 0..) |w, i| {
                    if (i > 0) p.put("; ");
                    p.put(std.mem.trim(u8, w, " "));
                }
                p.put(")) do");
                p.block(n.children[0]);
                p.word("done");
            },
            .case_ => {
                p.put("case ");
                p.put(n.words[0]);
                p.put(" in");
                p.indent += 1;
                for (n.cases) |item| {
                    p.line();
                    p.put("(");
                    for (item.patterns, 0..) |w, i| {
                        if (i > 0) p.put("|");
                        p.put(w);
                    }
                    p.put(") ");
                    p.indent += 1;
                    if (item.body) |b| p.command(b);
                    p.indent -= 1;
                    p.put(switch (item.term) {
                        0 => " ;;",
                        1 => " ;&",
                        else => " ;|",
                    });
                }
                p.indent -= 1;
                p.word("esac");
            },
            .dbracket => {
                p.put("[[ ");
                p.words(n.words);
                p.put(" ]]");
            },
            .arith => {
                p.put("((");
                p.put(n.words[0]);
                p.put("))");
            },
            .funcdef => {
                p.put(n.name);
                p.put(" () ");
                return p.function(n.children[0]);
            },
            .anon => {
                p.put("() ");
                p.function(n.children[0]);
                for (n.words) |w| {
                    p.put(" ");
                    p.put(w);
                }
            },
            .autoload => p.put("builtin autoload -XU"),
        }
        p.redirections(n);
    }
    fn loop(p: *Printer, n: *Node) void {
        p.word("do");
        p.block(n);
        p.word("done");
    }
    fn function(p: *Printer, n: *Node) void {
        p.put("{");
        p.block(if (n.kind == .group) n.children[0] else n);
        p.word("}");
        if (n.kind == .group) p.redirections(n);
    }
    fn simple(p: *Printer, n: *Node) void {
        for (n.assigns) |as| {
            p.put(as.name);
            p.put(if (as.append) "+=" else "=");
            p.put(as.value);
            p.put(" ");
        }
        p.words(n.words);
        if (n.words.len > 1 and isAssign(n.words[n.words.len - 1])) for ([_][]const u8{ "typeset", "local", "declare", "export", "readonly", "integer", "float" }) |x| {
            if (u.same(x, n.words[0])) p.put(" ");
        };
        for (n.redirs, 0..) |r, i| {
            if (i > 0 or n.words.len > 0) p.put(" ");
            p.redirection(r);
        }
    }
    fn redirections(p: *Printer, n: *Node) void {
        for (n.redirs) |r| {
            p.put(" ");
            p.redirection(r);
        }
    }
    fn redirection(p: *Printer, r: P.Redir) void {
        const own: i32 = switch (r.op) {
            .in, .dup_in, .heredoc, .herestr, .rdwr => 0,
            else => 1,
        };
        if (r.fdvar.len > 0) {
            p.put("{");
            p.put(r.fdvar);
            p.put("}");
        } else if (r.fd != own) u.putUint(p.o, @intCast(@max(r.fd, 0)), 10, 0, '0');
        p.put(switch (r.op) {
            .in => "< ",
            .out => "> ",
            .append => ">> ",
            .dup_in => "<&",
            .dup_out => ">&",
            .rdwr => "<> ",
            .clobber => ">| ",
            .heredoc => if (r.heredoc.?.strip) "<<-" else "<<",
            .herestr => "<<< ",
            .both_out => "&> ",
            .both_append => "&>> ",
        });
        if (r.heredoc) |h| {
            if (h.quoted) p.put("'");
            p.put(h.delim);
            if (h.quoted) p.put("'");
            p.pending.push(h);
        } else p.put(r.word);
    }
};

/// What is between the braces of a function.
pub fn inner(o: *u.Vec(u8), body: *Node) void {
    var p = Printer{ .o = o, .indent = 1, .pending = u.Vec(*P.HereDoc).init(o.a) };
    p.put("\t");
    p.command(if (body.kind == .group) body.children[0] else body);
    p.indent = 0;
    p.line();
}
pub fn function(o: *u.Vec(u8), name: []const u8, body: *Node) void {
    var p = Printer{ .o = o, .pending = u.Vec(*P.HereDoc).init(o.a) };
    p.put(name);
    p.put(" () ");
    if (body.kind == .autoload) {
        p.put("{\n\t# undefined\n\tbuiltin autoload -XU\n}\n");
        return;
    }
    p.function(body);
    p.put("\n");
}
/// One command on one line.
pub fn command(o: *u.Vec(u8), n: *Node) void {
    var p = Printer{ .o = o, .one_line = true, .pending = u.Vec(*P.HereDoc).init(o.a) };
    p.command(n);
}
