// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// awklib.zig - what `@include "name"` finds when no such file is installed: the library functions
// that the GNU awk manual describes, written anew.
pub const files = [_]struct { []const u8, []const u8 }{
    .{ "assert", "function assert(cond, text) { if (!cond) { printf(\"%s:%d: assertion failed: %s\\n\", FILENAME, FNR, text) > \"/dev/stderr\"; _assert_exit = 1; exit 1 } }\nEND { if (_assert_exit) exit 1 }\n" },
    .{ "bits2str", "function bits2str(bits,   s) { if (bits == 0) return \"0\"; for (; bits != 0; bits = rshift(bits, 1)) s = (and(bits, 1) ? \"1\" : \"0\") s; while (length(s) % 8 != 0) s = \"0\" s; return s }\n" },
    .{ "cliff_rand", "BEGIN { _cliff_seed = 0.1 }\nfunction cliff_rand() { _cliff_seed = (100 * log(_cliff_seed)) % 1; if (_cliff_seed < 0) _cliff_seed = -_cliff_seed; return _cliff_seed }\n" },
    .{ "ctime", "function ctime(ts, format) { format = \"%a %b %e %H:%M:%S %Z %Y\"; if (ts == 0) ts = systime(); return strftime(format, ts) }\n" },
    .{ "ftrans", "FNR == 1 { if (_ftrans_name != \"\") endfile(_ftrans_name); _ftrans_name = FILENAME; beginfile(FILENAME) }\nEND { endfile(_ftrans_name) }\n" },
    .{ "getopt", 
    \\function getopt(argc, argv, options,   opt, at, word) {
    \\    if (length(options) == 0) return -1
    \\    word = argv[Optind]
    \\    if (word == "--") { Optind++; _opti = 0; return -1 }
    \\    if (word !~ /^-[^:[:space:]]/) { _opti = 0; return -1 }
    \\    if (_opti == 0) _opti = 2
    \\    opt = substr(word, _opti, 1)
    \\    Optopt = opt
    \\    at = index(options, opt)
    \\    if (at == 0) {
    \\        if (Opterr) printf("%c -- invalid option\n", opt) > "/dev/stderr"
    \\        if (_opti >= length(word)) { Optind++; _opti = 0 } else _opti++
    \\        return "?"
    \\    }
    \\    if (substr(options, at + 1, 1) == ":") {
    \\        if (length(substr(word, _opti + 1)) > 0) Optarg = substr(word, _opti + 1)
    \\        else Optarg = argv[++Optind]
    \\        _opti = 0
    \\    } else Optarg = ""
    \\    if (_opti == 0 || _opti >= length(word)) { Optind++; _opti = 0 } else _opti++
    \\    return opt
    \\}
    \\BEGIN { Opterr = 1; Optind = 1 }
    \\
    },
    .{ "gettime", 
    \\function getlocaltime(time,   now, v) {
    \\    now = systime()
    \\    delete time
    \\    split(strftime("%S %M %H %d %m %y %Y %w %j %p %B %b %A %a %Z %U %W", now), v, " ")
    \\    time["second"] = v[1] + 0; time["minute"] = v[2] + 0; time["hour"] = v[3] + 0; time["althour"] = strftime("%I", now) + 0
    \\    time["monthday"] = v[4] + 0; time["month"] = v[5] + 0; time["monthname"] = v[11]; time["shortmonth"] = v[12]
    \\    time["year"] = v[6] + 0; time["fullyear"] = v[7] + 0; time["weekday"] = v[8] + 0; time["altweekday"] = strftime("%u", now) + 0
    \\    time["dayname"] = v[13]; time["shortdayname"] = v[14]; time["yearday"] = v[9] + 0; time["timezone"] = v[15]
    \\    time["ampm"] = v[10]; time["weeknum"] = v[16] + 0; time["altweeknum"] = v[17] + 0
    \\    return strftime("%a %b %e %H:%M:%S %Z %Y", now)
    \\}
    \\
    },
    .{ "have_mpfr", "function adequate_math_precision(n) { return 1 != (1 + (1 / (2 ^ (n - 1)))) }\n" },
    .{ "intdiv0", "function intdiv0(numerator, denominator, result) { delete result; result[\"quotient\"] = int(int(numerator) / int(denominator)); result[\"remainder\"] = int(numerator) % int(denominator); return 0 }\n" },
    .{ "isnumeric", "function isnumeric(x,   f) { switch (typeof(x)) { case \"strnum\": case \"number\": return 1; case \"string\": return split(x, f, \" \") == 1 && typeof(f[1]) == \"strnum\"; default: return 0 } }\n" },
    .{ "join", "function join(array, start, end, sep,   out, i) { if (sep == \"\") sep = \" \"; else if (sep == SUBSEP) sep = \"\"; out = array[start]; for (i = start + 1; i <= end; i++) out = out sep array[i]; return out }\n" },
    .{ "noassign", "function disable_assigns(argc, argv,   i) { for (i = 1; i < argc; i++) if (argv[i] ~ /^([[:alpha:]_][[:alnum:]_]*::)?[[:alpha:]_][[:alnum:]_]*=/) argv[i] = \"./\" argv[i] }\nBEGIN { if (No_command_assign) disable_assigns(ARGC, ARGV) }\n" },
    .{ "ord", "BEGIN { for (_ord_i = 0; _ord_i < 256; _ord_i++) _ord_[sprintf(\"%c\", _ord_i)] = _ord_i }\nfunction ord(str) { return _ord_[substr(str, 1, 1)] }\nfunction chr(c) { return sprintf(\"%c\", c + 0) }\n" },
    .{ "processarray", "function process_array(arr, name, process, do_arrays,   i, full) { for (i in arr) { full = name \"[\" i \"]\"; if (isarray(arr[i])) { if (do_arrays) @process(full, arr[i]); process_array(arr[i], full, process, do_arrays) } else @process(full, arr[i]) } }\n" },
    .{ "quicksort", 
    \\function quicksort(data, left, right, less_than,   i, last) {
    \\    if (left >= right) return
    \\    quicksort_swap(data, left, int((left + right) / 2))
    \\    last = left
    \\    for (i = left + 1; i <= right; i++) if (@less_than(data[i], data[left])) quicksort_swap(data, ++last, i)
    \\    quicksort_swap(data, left, last)
    \\    quicksort(data, left, last - 1, less_than)
    \\    quicksort(data, last + 1, right, less_than)
    \\}
    \\function quicksort_swap(data, i, j,   t) { t = data[i]; data[i] = data[j]; data[j] = t }
    \\
    },
    .{ "readable", "BEGIN { for (_rd_i = 1; _rd_i < ARGC; _rd_i++) { if (ARGV[_rd_i] ~ /^[[:alpha:]_][[:alnum:]_]*=/ || ARGV[_rd_i] == \"-\" || ARGV[_rd_i] == \"/dev/stdin\") continue; if ((getline _rd_junk < ARGV[_rd_i]) < 0) delete ARGV[_rd_i]; else close(ARGV[_rd_i]) } }\n" },
    .{ "readfile", "function readfile(file,   text, rs) { rs = RS; RS = \"^$\"; getline text < file; close(file); RS = rs; return text }\n" },
    .{ "rewind", "function rewind(   i) { for (i = ARGC; i > ARGIND; i--) ARGV[i] = ARGV[i - 1]; ARGC++; ARGV[ARGIND + 1] = FILENAME; nextfile }\n" },
    .{ "round", "function round(x,   i, a, f) { i = int(x); if (i == x) return i; if (x < 0) { a = -x; i = int(a); f = a - i; return f >= .5 ? int(x) - 1 : int(x) } f = x - i; return f >= .5 ? i + 1 : i }\n" },
    .{ "shellquote", "function shell_quote(s,   q, x, n, i, out) { if (s == \"\") return \"\\\"\\\"\"; q = \"\\47\"; x = \"\\\"\" q \"\\\"\"; n = split(s, _sq, q); out = q _sq[1] q; for (i = 2; i <= n; i++) out = out x q _sq[i] q; return out }\n" },
    .{ "strtonum", "function mystrtonum(str) { return strtonum(str) }\n" },
    .{ "tocsv", "function tocsv(fields, sep,   i, j, n, out) { if (length(fields) == 0) return \"\"; if (sep == \"\") sep = \",\"; for (i in fields) if (i + 0 > n) n = i + 0; for (j = 1; j <= n; j++) { i = fields[j]; if (i ~ /[[:space:]\"]/ || index(i, sep)) { gsub(/\"/, \"\\\"\\\"\", i); i = \"\\\"\" i \"\\\"\" } out = out (j > 1 ? sep : \"\") i } return out }\nfunction tocsv_rec(sep,   i, f) { if (NF == 0) return \"\"; for (i = 1; i <= NF; i++) f[i] = $i; return tocsv(f, sep) }\n" },
    .{ "walkarray", "function walk_array(arr, name,   i) { for (i in arr) if (isarray(arr[i])) walk_array(arr[i], (name \"[\" i \"]\")); else printf(\"%s[%s] = %s\\n\", name, i, arr[i]) }\n" },
    .{ "zerofile", "BEGINFILE { _zf_seen = 0 }\n{ _zf_seen = 1 }\nENDFILE { if (!_zf_seen) zerofile(FILENAME, ARGIND) }\n" },
};
