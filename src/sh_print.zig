// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_print.zig - commands back to text, laid out like bash does (declare -f, type, jobs)
const std = @import("std");
const u = @import("util.zig");
const P = @import("sh_parse.zig");
const S = @import("sh.zig");
const Node = P.Node;

/// A word as bash prints it: array(...) without extra blanks, $'...' as '...'.
fn putWord(o: *u.Vec(u8), w: []const u8) void {
    if (w.len > 1 and w[0] == '(' and w[w.len - 1] == ')') {
        var arena = std.heap.ArenaAllocator.init(u.alloc);
        defer arena.deinit();
        o.push('(');
        for (S.splitArrayWords(arena.allocator(), w[1 .. w.len - 1]), 0..) |x, i| {
            if (i > 0) o.push(' ');
            putWord(o, x);
        }
        return o.push(')');
    }
    var i: usize = 0;
    while (i < w.len) switch (w[i]) {
        '=' => {
            o.push('=');
            i += 1;
            if (i + 1 < w.len and w[i] == '(' and P.Parser.validName(std.mem.trimEnd(u8, w[0 .. i - 1], "+"))) return putWord(o, w[i..]);
        },
        '$' => if (i + 1 < w.len and w[i + 1] == '\'') {
            var arena = std.heap.ArenaAllocator.init(u.alloc);
            defer arena.deinit();
            var j = i + 2;
            while (j < w.len and w[j] != '\'') j += if (w[j] == '\\') 2 else 1;
            o.push('\'');
            for (S.ansiText(arena.allocator(), w[@min(i + 2, w.len)..@min(j, w.len)])) |ch| if (ch == '\'') o.pushSlice("'\\''") else o.push(ch);
            o.push('\'');
            i = @min(j + 1, w.len);
        } else {
            const end = @max(S.skipQuotedRaw(w, i), i + 1);
            o.pushSlice(w[i..end]);
            i = end;
        },
        '\\', '\'', '"', '`' => {
            const end = @max(S.skipQuotedRaw(w, i), i + 1);
            o.pushSlice(w[i..end]);
            i = end;
        },
        else => {
            o.push(w[i]);
            i += 1;
        },
    };
}

const Printer = struct {
    o: *u.Vec(u8),
    indent: usize = 0,
    in_func: u32 = 0, // in a function definition: one command per line
    same_line: u32 = 0, // the next commands that go on the current line
    pending: u.Vec(*P.HereDoc),
    had_heredoc: bool = false,

    fn put(p: *Printer, s: []const u8) void {
        p.o.pushSlice(s);
    }
    fn line(p: *Printer, s: []const u8) void {
        p.o.push('\n');
        p.o.pushN(' ', p.indent);
        p.put(s);
    }
    fn semicolon(p: *Printer) void {
        const t = p.o.items;
        if (t.len > 0 and (t[t.len - 1] == '&' or t[t.len - 1] == '\n')) return;
        p.put(";");
    }
    /// `joint` and then the here-documents of the commands before it.
    fn heredocs(p: *Printer, joint: []const u8) void {
        if (!std.mem.eql(u8, joint, ";")) p.put(joint);
        if (p.pending.items.len == 0) return;
        p.put("\n");
        for (p.pending.items) |h| {
            p.put(h.body);
            p.put(h.delim);
            p.put("\n");
        }
        p.pending.items.len = 0;
        if (joint.len > 0 and !std.mem.eql(u8, joint, ";")) p.put(" ");
        p.had_heredoc = true;
    }

    fn body(p: *Printer, n: ?*Node) void {
        p.indent += 4;
        if (n) |x| p.command(x);
        p.indent -= 4;
        p.heredocs("");
    }
    fn after(p: *Printer, n: *Node) void {
        p.same_line += 1;
        p.command(n);
    }
    fn words(p: *Printer, list: []const []const u8) void {
        for (list, 0..) |w, i| {
            if (i > 0) p.put(" ");
            putWord(p.o, w);
        }
    }

    fn command(p: *Printer, n: *Node) void {
        // a list or a group of one stands for that one
        if (n.kind == .list and n.children.len == 0) return;
        if (p.same_line > 0) p.same_line -= 1 else p.o.pushN(' ', p.indent);
        switch (n.kind) {
            .simple => return p.simple(n),
            .list => {
                p.after(n.children[0]);
                for (n.ops, 0..) |op, i| {
                    const last = i + 1 == n.children.len;
                    if (op == '&') {
                        p.heredocs(" &");
                        if (last) return;
                        p.put(" ");
                        p.after(n.children[i + 1]);
                        continue;
                    }
                    if (last) return;
                    if (p.pending.items.len > 0) {
                        p.heredocs(if (p.in_func > 0) "" else ";");
                    } else if (p.had_heredoc) {
                        p.had_heredoc = false;
                    } else p.put(";");
                    if (p.in_func > 0) {
                        p.put("\n");
                        p.command(n.children[i + 1]);
                    } else {
                        p.put(" ");
                        p.after(n.children[i + 1]);
                    }
                }
                return;
            },
            .andor => {
                p.after(n.children[0]);
                for (n.ops, 1..) |op, i| {
                    p.heredocs(if (op == '&') " && " else " || ");
                    p.after(n.children[i]);
                }
                return;
            },
            .pipeline => {
                if (n.negate) p.put("! ");
                p.after(n.children[0]);
                for (n.children[1..]) |ch| {
                    p.heredocs(" |");
                    p.put(" ");
                    p.after(ch);
                }
                return;
            },
            .time_ => {
                p.put(if (n.has_in) "time -p " else "time ");
                return p.after(n.children[0]);
            },
            .coproc => {
                p.put("coproc ");
                if (n.has_in or n.children[0].kind != .simple) {
                    p.put(n.name);
                    p.put(" ");
                }
                return p.after(n.children[0]);
            },
            .subshell => {
                p.put("( ");
                p.after(n.children[0]);
                p.heredocs("");
                p.put(" )");
            },
            .group => {
                p.put("{ ");
                if (p.in_func > 0) {
                    p.put("\n");
                    p.body(n.children[0]);
                    p.line("}");
                } else {
                    p.after(n.children[0]);
                    p.heredocs("");
                    p.semicolon();
                    p.put(" }");
                }
            },
            .if_ => p.ifParts(n, 0),
            .while_, .until_ => {
                p.put(if (n.kind == .while_) "while " else "until ");
                p.after(n.children[0]);
                p.heredocs("");
                p.semicolon();
                p.put(" do\n");
                p.body(n.children[1]);
                p.semicolon();
                p.line("done");
            },
            .for_, .select_ => {
                p.put(if (n.kind == .for_) "for " else "select ");
                p.put(n.name);
                p.put(" in ");
                if (n.has_in) p.words(n.words) else p.put("\"$@\"");
                p.put(";");
                p.loop(n.children[0]);
            },
            .for_arith => {
                p.put("for ((");
                for (n.words, 0..) |w, i| {
                    if (i > 0) p.put("; ");
                    p.put(if (w.len == 0) "1" else w);
                }
                p.put("))");
                p.loop(n.children[0]);
            },
            .case_ => {
                p.put("case ");
                p.put(n.words[0]);
                p.put(" in ");
                p.indent += 4;
                for (n.cases) |item| {
                    p.line("");
                    for (item.patterns, 0..) |w, i| {
                        if (i > 0) p.put(" | ");
                        p.put(w);
                    }
                    p.put(")\n");
                    p.body(item.body);
                    p.line(switch (item.term) {
                        0 => ";;",
                        1 => ";&",
                        else => ";;&",
                    });
                }
                p.indent -= 4;
                p.line("esac");
            },
            .dbracket => {
                p.put("[[ ");
                p.condition(n.words);
                p.put(" ]]");
            },
            .arith => {
                p.put("((");
                p.put(n.words[0]);
                p.put("))");
            },
            .repeat_, .anon, .always, .autoload => {}, // of zsh, see sh_zprint.zig
            .funcdef => {
                p.put("function ");
                p.put(n.name);
                p.put(" () \n");
                p.o.pushN(' ', p.indent);
                return p.function(n.children[0]);
            },
        }
        p.redirections(n);
    }

    fn loop(p: *Printer, n: *Node) void {
        p.line("do\n");
        p.body(n);
        p.semicolon();
        p.line("done");
    }

    /// The parts of an `if` from children[at] on; an `elif` is an `if` in the `else`.
    fn ifParts(p: *Printer, n: *Node, at: usize) void {
        p.put("if ");
        p.after(n.children[at]);
        p.heredocs("");
        p.semicolon();
        p.put(" then\n");
        p.body(n.children[at + 1]);
        const rest = n.children.len - at - 2;
        if (rest > 0) {
            p.semicolon();
            p.line("else\n");
            if (rest == 1) p.body(n.children[at + 2]) else {
                p.indent += 4;
                p.o.pushN(' ', p.indent);
                p.ifParts(n, at + 2);
                p.indent -= 4;
                p.heredocs("");
            }
        }
        p.semicolon();
        p.line("fi");
    }

    fn function(p: *Printer, n: *Node) void {
        p.put("{ \n");
        p.in_func += 1;
        const saved = p.same_line;
        p.same_line = 0;
        p.body(if (n.kind == .group) n.children[0] else n);
        p.in_func -= 1;
        p.same_line = saved;
        p.line("}");
        if (n.kind == .group) p.redirections(n);
    }

    /// The tokens of [[ ]]; a lone word is written as the test that it is.
    fn condition(p: *Printer, t: []const []const u8) void {
        const same = u.same;
        var i: usize = 0;
        var start = true; // a test begins here
        while (i < t.len) : (i += 1) {
            const w = t[i];
            if (i > 0) p.put(" ");
            const connects = same(w, "&&") or same(w, "||");
            if (connects or same(w, "!") or same(w, "(") or same(w, ")")) {
                p.put(w);
                if (!same(w, ")")) start = true;
                continue;
            }
            const next = if (i + 1 < t.len) t[i + 1] else ")";
            if (start and (same(next, "&&") or same(next, "||") or same(next, ")"))) p.put("-n ");
            start = false;
            p.put(w);
        }
    }

    fn simple(p: *Printer, n: *Node) void {
        var first = true;
        for (n.assigns) |as| {
            if (!first) p.put(" ");
            first = false;
            p.put(as.name);
            p.put(if (as.append) "+=" else "=");
            putWord(p.o, as.value);
        }
        for (n.words) |w| {
            if (!first) p.put(" ");
            first = false;
            putWord(p.o, w);
        }
        for (n.redirs) |r| {
            if (!first) p.put(" ");
            first = false;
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
        const w = r.word;
        const duplicates = r.op == .dup_in or r.op == .dup_out;
        const digits = for (w) |ch| {
            if (!std.ascii.isDigit(ch)) break false;
        } else w.len > 0;
        const close = duplicates and std.mem.eql(u8, w, "-");
        const own: i32 = switch (r.op) {
            .in, .dup_in, .heredoc, .herestr => 0,
            else => 1,
        };
        // >&word without a number is &>word
        if (r.op == .dup_out and r.fd == 1 and r.fdvar.len == 0 and !digits and !close and w.len > 0 and w[0] != '$' and w[0] != '"') {
            p.put("&> ");
            return p.put(w);
        }
        if (r.fdvar.len > 0) {
            p.put("{");
            p.put(r.fdvar);
            p.put("}");
        } else if (r.op != .both_out and r.op != .both_append and (r.fd != own or digits and duplicates or close)) {
            var b: [16]u8 = undefined;
            p.put(u.bufPrint(&b, "{d}", .{r.fd}) catch "");
        }
        p.put(switch (r.op) {
            .in => "< ",
            .out => "> ",
            .append => ">> ",
            .dup_in => if (close) ">&" else "<&",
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
        } else p.put(w);
    }
};

/// One command, as `jobs` and $BASH_COMMAND show it.
pub fn command(o: *u.Vec(u8), n: *Node) void {
    var p = Printer{ .o = o, .pending = u.Vec(*P.HereDoc).init(o.a), .same_line = 1 };
    p.command(n);
    p.heredocs("");
}

/// The definition of a function; without a name what the environment gets for it.
pub fn function(o: *u.Vec(u8), name: []const u8, body: *Node) void {
    var p = Printer{ .o = o, .pending = u.Vec(*P.HereDoc).init(o.a) };
    p.put(name);
    p.put(if (name.len > 0) " () \n" else "() ");
    p.function(body);
    p.put("\n");
}
