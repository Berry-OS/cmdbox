// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// main.zig - cmdbox: multi-call binary (busybox replacement)
const std = @import("std");
const locale = @cImport({
    @cInclude("locale.h");
});
const util = @import("util.zig");
const core = @import("core.zig");
const shell = @import("sh.zig");
comptime {
    const x87 = @import("x87.zig");
    if (x87.needed) for (.{ "floor", "ceil", "floorf", "ceilf", "round" }) |name| @export(&@field(x87, name), .{ .name = name });
    const time64 = @import("time64.zig");
    if (time64.needed) for (.{ "localtime_r", "gmtime_r", "localtime", "gmtime", "time", "mktime", "timegm" }) |name| @export(&@field(time64, name), .{ .name = name });
    _ = @import("memops.zig"); // exports memcpy and memset
}

// A panic only has to say what went wrong: std's default handler would link the whole
// DWARF/ELF unwinder (plus zstd and std.Progress) and reserve a 256 KiB signal stack.
extern fn getauxval(kind: c_ulong) c_ulong;
pub const panic = std.debug.FullPanic(panicMessage);
fn panicMessage(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    util.err("cmdbox: panic: ");
    util.err(msg);
    util.err("\n");
    std.os.linux.exit_group(134);
}
pub const std_options: std.Options = .{ .enable_segfault_handler = false, .signal_stack_size = null };

const Applet = struct {
    name: []const u8,
    run: *const fn (args: []const []const u8) u8,
};

fn a(name: []const u8, run: *const fn (args: []const []const u8) u8) Applet {
    return .{ .name = name, .run = run };
}

pub const applets = [_]Applet{
    // core file / dir
    a("cat", @import("cat.zig").run),
    a("base64", @import("base64.zig").run),
    a("gzip", @import("gzip.zig").gzip),
    a("gunzip", @import("gzip.zig").gunzip),
    a("zcat", @import("gzip.zig").zcat),
    a("zgrep", @import("zscripts.zig").named("zgrep")),
    a("zegrep", @import("zscripts.zig").named("zegrep")),
    a("zfgrep", @import("zscripts.zig").named("zfgrep")),
    a("zcmp", @import("zscripts.zig").named("zcmp")),
    a("zdiff", @import("zscripts.zig").named("zdiff")),
    a("zless", @import("zscripts.zig").named("zless")),
    a("zmore", @import("zscripts.zig").named("zmore")),
    a("zforce", @import("zscripts.zig").named("zforce")),
    a("znew", @import("zscripts.zig").named("znew")),
    a("gzexe", @import("zscripts.zig").named("gzexe")),
    a("ls", @import("ls.zig").run),
    a("cp", @import("cpmv.zig").cp),
    a("mv", @import("cpmv.zig").mv),
    a("rm", @import("rmops.zig").rm),
    a("mkdir", @import("rmops.zig").mkdir),
    a("rmdir", @import("rmops.zig").rmdir),
    a("touch", @import("touch.zig").run),
    a("ln", @import("cpmv.zig").ln),
    a("chmod", @import("permissions.zig").chmod),
    a("chown", @import("ownership.zig").chown),
    a("chgrp", @import("ownership.zig").chgrp),
    a("mkfifo", @import("basic.zig").mkfifo),
    a("mktemp", @import("mktemp.zig").run),
    a("mknod", @import("basic.zig").mknod),
    a("basename", core.basenameApp),
    a("dirname", @import("basic.zig").dirname),
    a("readlink", @import("paths.zig").readlink),
    a("realpath", @import("paths.zig").realpath),
    a("pwd", @import("basic.zig").pwd),
    a("which", @import("basic.zig").which),
    a("clear", @import("basic.zig").clear),
    // text
    a("wc", @import("wc.zig").run),
    a("cut", @import("cut.zig").run),
    a("head", @import("headtail.zig").head),
    a("tail", @import("headtail.zig").tail),
    a("grep", @import("grep.zig").run),
    a("egrep", @import("grep.zig").egrep),
    a("fgrep", @import("grep.zig").fgrep),
    a("rg", @import("rg.zig").run),
    a("sed", @import("sed.zig").run),
    a("awk", @import("awk.zig").run),
    a("gawk", @import("awk.zig").run),
    a("tr", @import("tr.zig").run),
    a("sort", @import("sort.zig").run),
    a("uniq", @import("uniq.zig").run),
    a("tac", @import("textmisc.zig").tac),
    a("rev", @import("textmisc.zig").rev),
    a("nl", @import("textmisc.zig").nl),
    a("fold", @import("textmisc.zig").fold),
    a("paste", @import("textmisc.zig").paste),
    a("comm", @import("textmisc.zig").comm),
    a("expand", @import("textmisc.zig").expand),
    a("unexpand", @import("textmisc.zig").unexpand),
    a("shuf", @import("shuf.zig").run),
    a("column", @import("column.zig").run),
    a("strings", @import("bintext.zig").strings),
    a("xxd", @import("bintext.zig").xxd),
    a("expr", @import("misc.zig").expr),
    a("timeout", @import("misc.zig").timeout),
    a("watch", @import("watch.zig").run),
    a("flock", @import("proclock.zig").flock),
    a("setsid", @import("proclock.zig").setsid),
    a("printenv", @import("misc.zig").printenv),
    a("nproc", @import("misc.zig").nproc),
    a("tty", @import("misc.zig").tty),
    a("arch", @import("misc.zig").arch),
    a("truncate", @import("misc.zig").truncate),
    a("link", @import("misc.zig").link),
    a("unlink", @import("misc.zig").unlink),
    a("uptime", @import("misc.zig").uptime),
    a("pidof", @import("misc.zig").pidof),
    a("pgrep", @import("misc.zig").pgrep),
    a("pkill", @import("misc.zig").pkill),
    a("find", @import("find.zig").find),
    a("tree", @import("tree.zig").run),
    a("xargs", @import("find.zig").xargs),
    a("stat", @import("fileutil.zig").stat),
    a("du", @import("fileutil.zig").du),
    a("dd", @import("fileutil.zig").dd),
    a("split", @import("split.zig").run),
    a("install", @import("fileutil.zig").install),
    a("od", @import("od.zig").run),
    a("renice", @import("sysutil.zig").renice),
    a("time", @import("sysutil.zig").time),
    a("dmesg", @import("dmesg.zig").dmesg),
    a("reset", @import("sysutil.zig").reset),
    a("logger", @import("sysutil.zig").logger),
    a("sysctl", @import("sysutil.zig").sysctl),
    a("chroot", @import("sysutil.zig").chroot),
    a("pivot_root", @import("sysutil.zig").pivot_root),
    a("lsmod", @import("sysutil.zig").lsmod),
    a("insmod", @import("sysutil.zig").insmod),
    a("rmmod", @import("sysutil.zig").rmmod),
    a("swapon", @import("sysutil.zig").swapon),
    a("chvt", @import("sysutil2.zig").chvt),
    a("fgconsole", @import("sysutil2.zig").fgconsole),
    a("fstrim", @import("sysutil2.zig").fstrim),
    a("eject", @import("sysutil2.zig").eject),
    a("findfs", @import("sysutil2.zig").findfs),
    a("fsck", @import("sysutil2.zig").fsck),
    a("lspci", @import("pci.zig").lspci),
    a("lsusb", @import("pci.zig").lsusb),
    a("passwd", @import("passwd.zig").passwd),
    a("chpasswd", @import("passwd.zig").chpasswd),
    a("su", @import("su.zig").su),
    a("arping", @import("nettools3.zig").arping),
    a("rdate", @import("nettools3.zig").rdate),
    a("whois", @import("nettools3.zig").whois),
    a("telnet", @import("nettools3.zig").telnet),
    a("traceroute", @import("nettools3.zig").traceroute),
    a("traceroute6", @import("nettools3.zig").traceroute6),
    a("ftpput", @import("nettools3.zig").ftpput),
    a("ntpd", @import("nettools3.zig").ntpd),
    a("crond", @import("crond.zig").crond),
    a("fdisk", @import("fdisk.zig").fdisk),
    a("dpkg", @import("dpkg.zig").dpkg),
    a("hdparm", @import("hdparm.zig").hdparm),
    a("mkfs.vfat", @import("mkfs.zig").mkfsVfat),
    a("mkfs.fat", @import("mkfs.zig").mkfsVfat),
    a("mkfs.msdos", @import("mkfs.zig").mkfsVfat),
    a("mkdosfs", @import("mkfs.zig").mkfsVfat),
    a("mke2fs", @import("mkfs.zig").mke2fs),
    a("mkfs.ext2", @import("mkfs.zig").mke2fs),
    a("mkfs.ext4", @import("mkfs.zig").mkfsExt4),
    a("mkfs.reiser", @import("mkfs.zig").mkfsReiser),
    a("udhcpc", @import("dhcp.zig").udhcpc),
    a("udhcpd", @import("dhcp.zig").udhcpd),
    a("dumpleases", @import("dhcp.zig").dumpleases),
    a("dhcprelay", @import("dhcp.zig").dhcprelay),
    a("swapoff", @import("sysutil.zig").swapoff),
    a("mkswap", @import("sysutil.zig").mkswap),
    a("dnsdomainname", @import("sysutil.zig").dnsdomainname),
    a("killall5", @import("sysutil.zig").killall5),
    a("add-shell", @import("sysutil.zig").add_shell),
    a("remove-shell", @import("sysutil.zig").remove_shell),
    a("fuser", @import("fuser.zig").run),
    a("less", @import("pager.zig").less),
    a("more", @import("pager.zig").more),
    a("lsattr", @import("attr.zig").lsattr),
    a("chattr", @import("attr.zig").chattr),
    a("losetup", @import("losetup.zig").run),
    a("blkid", @import("blk.zig").blkid),
    a("lsblk", @import("blk.zig").lsblk),
    a("findmnt", @import("blk.zig").findmnt),
    a("amixer", @import("alsa.zig").amixer),
    a("alsactl", @import("alsa.zig").alsactl),
    a("pstree", @import("pstree.zig").run),
    a("top", @import("top.zig").run),
    a("xz", @import("xz.zig").xz),
    a("unxz", @import("xz.zig").unxz),
    a("xzcat", @import("xz.zig").xzcat),
    a("lzma", @import("xz.zig").lzma),
    a("unlzma", @import("xz.zig").unlzma),
    a("lzcat", @import("xz.zig").lzcat),
    a("xzdec", @import("xz.zig").xzcat),
    a("lzmadec", @import("xz.zig").lzcat),
    a("xzgrep", @import("zscripts.zig").named("xzgrep")),
    a("xzegrep", @import("zscripts.zig").named("xzegrep")),
    a("xzfgrep", @import("zscripts.zig").named("xzfgrep")),
    a("xzcmp", @import("zscripts.zig").named("xzcmp")),
    a("xzdiff", @import("zscripts.zig").named("xzdiff")),
    a("xzless", @import("zscripts.zig").named("xzless")),
    a("xzmore", @import("zscripts.zig").named("xzmore")),
    a("lzgrep", @import("zscripts.zig").named("lzgrep")),
    a("lzegrep", @import("zscripts.zig").named("lzegrep")),
    a("lzfgrep", @import("zscripts.zig").named("lzfgrep")),
    a("lzcmp", @import("zscripts.zig").named("lzcmp")),
    a("lzdiff", @import("zscripts.zig").named("lzdiff")),
    a("lzless", @import("zscripts.zig").named("lzless")),
    a("lzmore", @import("zscripts.zig").named("lzmore")),
    a("patch", @import("patch.zig").run),
    a("tar", @import("tar.zig").run),
    a("gtar", @import("tar.zig").run),
    a("jq", @import("jq.zig").run),
    a("zstd", @import("zstd.zig").zstd),
    a("unzstd", @import("zstd.zig").unzstd),
    a("zstdcat", @import("zstd.zig").zstdcat),
    a("zstdmt", @import("zstd.zig").zstd),
    a("pzstd", @import("zstd.zig").zstd),
    a("zstdgrep", @import("zscripts.zig").named("zstdgrep")),
    a("zstdless", @import("zscripts.zig").named("zstdless")),
    a("bzip2", @import("bzip2.zig").bzip2),
    a("bunzip2", @import("bzip2.zig").bunzip2),
    a("bzcat", @import("bzip2.zig").bzcat),
    a("bzip2recover", @import("bzip2.zig").recover),
    a("bzgrep", @import("zscripts.zig").named("bzgrep")),
    a("bzegrep", @import("zscripts.zig").named("bzegrep")),
    a("bzfgrep", @import("zscripts.zig").named("bzfgrep")),
    a("bzcmp", @import("zscripts.zig").named("bzcmp")),
    a("bzdiff", @import("zscripts.zig").named("bzdiff")),
    a("bzless", @import("zscripts.zig").named("bzless")),
    a("bzmore", @import("zscripts.zig").named("bzmore")),
    a("cpio", @import("cpio.zig").run),
    a("unzip", @import("zip.zig").unzip),
    a("zipinfo", @import("zip.zig").zipinfo),
    a("funzip", @import("zip.zig").funzip),
    a("zipgrep", @import("zscripts.zig").named("zipgrep")),
    a("zip", @import("zip.zig").zip),
    a("unrar", @import("unrar.zig").run),
    a("rpm2cpio", @import("rpm2cpio.zig").run),
    a("modinfo", @import("modinfo.zig").run),
    a("switch_root", @import("switch_root.zig").run),
    a("hexdump", @import("hexdump.zig").run),
    a("tee", @import("basic.zig").tee),
    a("cmp", @import("cmp.zig").run),
    a("diff", @import("diff.zig").run),
    a("cksum", @import("cksum.zig").run),
    a("md5sum", @import("checksum.zig").md5),
    a("sha1sum", @import("checksum.zig").sha1),
    a("sha256sum", @import("checksum.zig").sha256),
    a("sha224sum", @import("checksum.zig").sha224),
    a("sha384sum", @import("checksum.zig").sha384),
    a("sha512sum", @import("checksum.zig").sha512),
    a("b2sum", @import("checksum.zig").b2),
    // process / sys
    a("echo", core.echo),
    a("printf", @import("printf.zig").run),
    a("true", @import("basic.zig").trueApp),
    a("false", @import("basic.zig").falseApp),
    a("env", @import("basic.zig").env),
    a("sleep", @import("numbers.zig").sleep),
    a("seq", @import("numbers.zig").seq),
    a("yes", @import("basic.zig").yes),
    a("sync", @import("basic.zig").sync),
    a("hostname", @import("sysinfo.zig").hostname),
    a("uname", @import("sysinfo.zig").uname),
    a("date", @import("date.zig").run),
    a("id", @import("sysinfo.zig").id),
    a("whoami", @import("process.zig").whoami),
    a("groups", @import("process.zig").groups),
    a("pwdx", @import("process.zig").pwdx),
    a("nice", @import("basic.zig").nice),
    a("usleep", @import("process.zig").usleep),
    a("kill", @import("kill.zig").run),
    a("killall", @import("killall.zig").run),
    a("ps", @import("ps.zig").run),
    a("free", @import("free.zig").run),
    a("df", @import("df.zig").run),
    a("mount", @import("mount.zig").mount),
    a("umount", @import("mount.zig").umount),
    a("reboot", @import("power.zig").reboot),
    a("poweroff", @import("power.zig").poweroff),
    a("halt", @import("power.zig").halt),
    a("test", @import("test.zig").run),
    a("[", @import("test.zig").bracket),
    a("[[", @import("test.zig").doubleBracket),
    // network
    a("ping", @import("nettools2.zig").ping),
    a("ping6", @import("nettools2.zig").ping6),
    a("wget", @import("wget.zig").run),
    a("curl", @import("curl.zig").run),
    a("nc", @import("nc.zig").run),
    a("netcat", @import("nc.zig").run),
    a("nslookup", @import("nettools2.zig").nslookup),
    a("ip", @import("ip.zig").run),
    a("ss", @import("ss.zig").run),
    a("ifconfig", @import("nettools.zig").ifconfig),
    a("netstat", @import("nettools.zig").netstat),
    a("route", @import("nettools.zig").route),
    // shell
    a("sh", shell.runApplet),
    a("ash", shell.runApplet),
    a("bash", shell.runBash),
    a("zsh", shell.runZsh),
    a("vi", @import("vi.zig").run),
    a("help", help),
};

/// The applets by name, for a binary search: the shell looks one up for every command.
const by_name = sorted: {
    @setEvalBranchQuota(100_000);
    var order: [applets.len]u16 = undefined;
    for (&order, 0..) |*o, i| o.* = i;
    for (1..order.len) |i| { // insertion sort at compile time
        const x = order[i];
        var j = i;
        while (j > 0 and std.mem.order(u8, applets[x].name, applets[order[j - 1]].name) == .lt) : (j -= 1) order[j] = order[j - 1];
        order[j] = x;
    }
    break :sorted order;
};

pub fn findApplet(name: []const u8) ?*const fn (args: []const []const u8) u8 {
    var lo: usize = 0;
    var hi: usize = by_name.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const ap = &applets[by_name[mid]];
        switch (std.mem.order(u8, ap.name, name)) {
            .eq => return ap.run,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    util.raw_argv = init.args.vector;
    util.raw_env = init.environ.block.slice;
    const argv = util.raw_argv;
    if (argv.len == 0) return 127;
    var self_name = util.basename(std.mem.sliceTo(argv[0], 0));
    // A copy that is setuid is for su alone, whatever name it is started by.
    const linux = std.os.linux;
    if ((linux.geteuid() != linux.getuid() or linux.getegid() != linux.getgid()) and !std.mem.eql(u8, self_name, "su")) {
        const gid = linux.getgid();
        const uid = linux.getuid();
        if (linux.setresgid(gid, gid, gid) != 0 or linux.setresuid(uid, uid, uid) != 0) return 126;
    }
    _ = locale.setlocale(locale.LC_ALL, "");
    // a login shell is started as "-bash"
    if (self_name.len > 1 and self_name[0] == '-') self_name = self_name[1..];

    if (std.mem.startsWith(u8, self_name, "cmdbox") or std.mem.eql(u8, self_name, "busybox")) {
        if (argv.len < 2) return usage();
        const a1 = std.mem.sliceTo(argv[1], 0);
        if (std.mem.eql(u8, a1, "--version")) {
            util.out("cmdbox 0.4.0\n");
            return 0;
        }
        if (std.mem.eql(u8, a1, "--list") or std.mem.eql(u8, a1, "-l")) {
            listApplets();
            return 0;
        }
        if (std.mem.eql(u8, a1, "--help") or std.mem.eql(u8, a1, "-h") or std.mem.eql(u8, a1, "help")) {
            return usage();
        }
        const run = findApplet(a1) orelse {
            // invoked as a script interpreter (argv[0] is the binary itself):
            // "#!/path/to/cmdbox" gives us argv = [cmdbox, script, args...]
            if (isScript(a1)) return shell.runApplet(sliceArgs(argv[1..]));
            util.errf("cmdbox: applet not found: {s}\n", .{a1});
            return 127;
        };
        util.setProcName(a1);
        util.applet_name = a1;
        return runApplet(a1, run, sliceArgs(argv[2..]));
    }

    // invoked via symlink / argv[0]
    if (std.mem.eql(u8, self_name, "sh") or std.mem.eql(u8, self_name, "ash")) {
        return shell.runApplet(sliceArgs(argv[1..]));
    }
    if (std.mem.eql(u8, self_name, "bash")) return shell.runBash(sliceArgs(argv[1..]));
    if (std.mem.eql(u8, self_name, "zsh")) return shell.runZsh(sliceArgs(argv[1..]));
    if (findApplet(self_name)) |run| {
        util.applet_name = self_name;
        return runApplet(self_name, run, sliceArgs(argv[1..]));
    }
    // `exec -a name bash`: the file that was started still tells
    const file: usize = getauxval(31); // AT_EXECFN
    if (file != 0) {
        const started = util.basename(std.mem.span(@as([*:0]const u8, @ptrFromInt(file))));
        if (std.mem.eql(u8, started, "bash")) return shell.runBash(sliceArgs(argv[1..]));
        if (std.mem.eql(u8, started, "zsh")) return shell.runZsh(sliceArgs(argv[1..]));
        if (std.mem.eql(u8, started, "sh")) return shell.runApplet(sliceArgs(argv[1..]));
    }
    util.errf("{s}: applet not found\n", .{self_name});
    return 127;
}

// simple filter applets: no fork/exec/exit, no direct fd 1 access, not interactive
const buffered_applets = [_][]const u8{ "cut", "grep", "egrep", "fgrep", "rg", "wc", "tac", "rev", "nl", "fold", "paste", "comm", "expand", "unexpand", "sort", "head", "base64", "md5sum", "sha1sum", "cksum", "sha256sum", "sha224sum", "sha384sum", "sha512sum", "b2sum" };

fn runApplet(name: []const u8, run: *const fn (args: []const []const u8) u8, args: []const []const u8) u8 {
    for (buffered_applets) |n| if (std.mem.eql(u8, n, name)) {
        util.buffered = true;
        const rc = run(args);
        util.flush();
        return rc;
    };
    return run(args);
}

fn sliceArgs(argv: []const [*:0]const u8) []const []const u8 {
    var args = util.Vec([]const u8).init(util.alloc);
    for (argv) |p| args.push(std.mem.sliceTo(p, 0));
    return args.items;
}

// does the file exist and start with "#!"?
fn isScript(path: []const u8) bool {
    var f = util.File.open(path, .{ .ACCMODE = .RDONLY }, 0) orelse return false;
    defer f.close();
    var hdr: [2]u8 = undefined;
    return f.read(&hdr) == 2 and std.mem.eql(u8, &hdr, "#!");
}

fn listApplets() void {
    for (&applets, 0..) |*ap, i| {
        if (i > 0) util.out(" ");
        util.out(ap.name);
    }
    util.out("\n");
}


fn help(_: []const []const u8) u8 {
    return usage();
}

pub fn usage() u8 {
    util.out(
        "\n" ++
        "  \x1b[1;35mcmdbox\x1b[0m  \x1b[2m/ BERRY LINUX\x1b[0m\n" ++
        "  \x1b[2mOne binary. Essential Unix commands.\x1b[0m\n" ++
        "  \x1b[35m──────────────────────────────────────────────\x1b[0m\n" ++
        "\n" ++
        "  \x1b[1;36mUSAGE\x1b[0m\n" ++
        "    cmdbox \x1b[1m<applet>\x1b[0m [arguments...]\n" ++
        "    cmdbox \x1b[1m--list\x1b[0m\n" ++
        "    \x1b[1m<applet>\x1b[0m [arguments...]\n" ++
        "\n" ++
        "  \x1b[1;36mAVAILABLE APPLETS\x1b[0m\n" ++
        "\n"
    );

    listApplets();

    util.out(
        "\n" ++
        "  \x1b[35m──────────────────────────────────────────────\x1b[0m\n" ++
        "  \x1b[2mCopyright © 2026 Yuichiro Nakada / Project Berry Linux\x1b[0m\n" ++
        "\n"
    );

    return 0;
}
