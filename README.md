# 🧰 cmdbox — One binary. Many familiar Linux commands.

[**English**](README.md) · [**日本語**](README-ja.md)

![Linux](https://img.shields.io/badge/platform-Linux-2E3440?logo=linux&logoColor=white)
![Zig](https://img.shields.io/badge/written_in-Zig_0.16.x-F7A41D?logo=zig&logoColor=white)
![Static](https://img.shields.io/badge/build-static_musl-2563EB)
[![MPL 2.0](https://img.shields.io/badge/license-MPL--2.0-brightgreen)](LICENSE)

![cmdbox banner](assets/cmdbox-banner.svg)

**A compact, Zig-powered multicall command suite for Linux.** cmdbox brings everyday command-line tools together in a single executable. It aims for familiar behavior based on GNU coreutils, grep, sed, diffutils, and conventional `sh` implementations—while keeping the binary small and simple to deploy.

> **Compatibility note:** cmdbox is **not yet a complete drop-in replacement** for GNU tools or a full shell. Not every command or option is supported. See [COMPATIBILITY.md](COMPATIBILITY.md) for the current coverage and known differences.

## ✨ Why cmdbox?

| | What you get |
|---|---|
| 📦 **One executable** | Invoke multiple utilities through the same `cmdbox` binary. |
| 🪶 **Small footprint** | Size-focused `ReleaseSmall`, symbol stripping, and static musl linking. |
| 🔌 **No runtime shared libraries** | The release builds produce a standalone Linux ELF executable. |
| 🛠️ **Cross-target builds** | Build for x86, x86-64, and ARM Linux targets with Zig. |
| 🎨 **Terminal-friendly** | Color-aware `ls`, `grep`, and `diff`, plus ANSI escape support. |
| 🧪 **Compatibility-driven** | Automated comparisons against familiar GNU commands and shell behavior. |
| 📦 **RPM packaging** | Package utilities for regular systems or a purpose-built root filesystem. |

## 🚀 Quick start

With **Zig 0.16.x** installed on Linux:

```sh
# Build for the Linux host (static musl configuration)
zig build

# Discover the commands implemented in your build
./zig-out/bin/cmdbox --list

# Run a familiar utility
./zig-out/bin/cmdbox ls -la
```

No separate cross-compiler toolchain or external source download is needed for the direct Zig build. The resulting executable is at **`zig-out/bin/cmdbox`**.

## 🖥️ Try it

### Familiar commands, one entry point

```sh
cmdbox --list
cmdbox ls -la
cmdbox grep --color=always -n 'pattern' file
cmdbox diff --color=always -u old new
```

The examples assume `cmdbox` is on your `PATH`. While working in a fresh checkout, use `./zig-out/bin/cmdbox` instead.

### 🎨 Terminal colors

```sh
cmdbox ls --color=auto
cmdbox grep --color=always -n 'pattern' file
cmdbox diff --color=always -u old new

LS_COLORS='di=01;34:ln=01;36:ex=01;32:*.zig=33' cmdbox ls --color=always
GREP_COLORS='ms=01;31:fn=35:ln=32:se=36' cmdbox grep --color=always -Hn pattern file
```

For `ls`, `grep`, and `diff`, `--color=auto`, `always`, and `never` are available. The default is **no color**. `auto` checks whether standard output is connected to a terminal, so redirected output and pipelines remain uncolored. `grep` also considers settings such as `TERM=dumb`. `ls` uses `LS_COLORS`, `grep` uses `GREP_COLORS`, and `diff` offers `--palette`.

### 🌈 ANSI escapes and shell quoting

```sh
cmdbox echo -e '\e[31mRed\e[0m'
cmdbox printf '\033[1;34m%s\033[0m\n' 'Bold blue'
cmdbox printf '%b\n' '\e[38;5;196m256 colors\e[0m'
cmdbox printf '\e[38;2;12;34;56mRGB\e[0m\n'
cmdbox sh -c "echo \$'\e[32mGreen\e[0m'"
```

- **`echo -e`**: common control escapes (`\a`, `\b`, `\e`, `\f`, `\n`, `\r`, `\t`, `\v`, `\\`), octal/hex values, and `\c` to stop output; `-E` disables expansion.
- **`printf`**: escape expansion in the format string and `%b`, including `\uHHHH` and `\UHHHHHHHH`.
- **`sh`**: ANSI-C-style `$'…'` quoting.

ANSI SGR sequences can express standard, 256-color, and true-color (RGB) text. How they appear depends on your terminal; `printf` can also output cursor movement and screen-clearing sequences.

### 🐚 bash: a shell for scripts and for the terminal

```sh
cmdbox bash                              # line editing, history, completion, ~/.bashrc
cmdbox bash script.sh arg                # run a bash script
cmdbox bash -c 'echo "${BASH_VERSINFO[@]:0:2}"'
ln -s "$(command -v cmdbox)" ~/bin/bash  # for scripts that start with "#!/usr/bin/env bash"
```

The `bash` applet shares its engine with `sh` and adds what bash has on top: startup files and options, arrays and `[[ ]]`, coprocesses, `trap … DEBUG`, programmable completion, prompts with `\u@\h:\w\$`, `history` and `!!`. It is compared with the real bash; [COMPATIBILITY.md](COMPATIBILITY.md) lists what is missing (restricted mode, vi keys, `bind`). With the RPM, `/bin/bash` is cmdbox too.

### 🐚 zsh: the same engine with the rules of zsh

```sh
cmdbox zsh                               # ~/.zshrc, prompts, widgets, right prompt, history
cmdbox zsh -c 'a=(b c); echo ${(U)a[1]} **/*.zig(.om[1])'
usermod -s /bin/zsh "$USER"              # with the RPM: make it your login shell
```

`zsh` has the expansion flags, glob qualifiers, `zstyle`, `zparseopts`, `autoload`, hooks, options and `emulate` of zsh 5.9, and is compared with it. The line editor has the Emacs and the vi keys, and completion runs the functions of zsh 5.9 (`compinit`) unchanged; they come in a package of their own, `cmdbox-zsh-functions`, which may be left out. 58 small functions (`history-search-end`, `edit-command-line`, `select-word-style`, `surround`, `cdr`, `zmv`, `zargs`, `zcalc`, ...) are in the program itself: `autoload` is enough. Page Up and Page Down go through the commands in the history that begin with what is typed, and Home, End and Delete work without a setup (`bindkey` changes that). The `/etc/zshrc` of the RPM keeps the history in `~/.zsh_history` for the next shell. Oh My Zsh, powerlevel10k, pure, zsh-autosuggestions and zsh-syntax-highlighting draw the same screen as with the real zsh.

The RPM replaces the `bash` and `zsh` packages: `/bin/sh`, `/bin/bash` and `/bin/zsh` are cmdbox. New accounts get zsh; existing ones keep their shell until you change it.

It also replaces the packages `bzip2`, `cpio`, `curl`, `findutils`, `gawk`, `grep`, `gzip`, `jq`, `netcat`, `patch`, `ripgrep`, `sed`, `tar`, `telnet`, `time`, `tree`, `unrar`, `unzip`, `which`, `xxd`, `xz`, `zip` and `zstd`. [COMPATIBILITY.md](COMPATIBILITY.md) lists the few commands and features that are lost.

### 🔎 rg: search a whole directory

```sh
cmdbox rg 'TODO|FIXME'                   # recursive; skips .gitignore'd, hidden and binary files
cmdbox rg -t py -w -C2 parse src/        # file type, whole words, two lines of context
cmdbox rg -g '!*.min.js' -l -S needle    # leave out a glob, file names only, smart case
cmdbox rg -o '(\w+)@example' -r '$1'     # show a replacement (files are not changed)
cmdbox rg -U 'struct \{\n.*id' --json    # across lines, JSON output
```

It takes the options and the regex syntax of [ripgrep](https://github.com/BurntSushi/ripgrep) 14. The Unicode-aware regex engine is our own; its run time is linear in the input, so there is no catastrophic backtracking. `-P` switches to a Perl-compatible engine with look-around and back-references. The search is spread over the processors (`-j N`), and the results still always come sorted by path. See [COMPATIBILITY.md](COMPATIBILITY.md).

### 🧩 jq, tar, patch, zstd, ip, ss and more

```sh
cmdbox curl -s https://example.com/data.json | cmdbox jq -r '.items[] | [.id, .name] | @tsv'
cmdbox tar -czf src.tar.gz --exclude=.git src/   # gzip, bzip2, xz, lzma and zstd are built in
cmdbox zstd -9 big.log                           # big.log.zst; zstd -d, zstdcat
cmdbox patch -p1 --dry-run < fix.diff
cmdbox ip -br addr; cmdbox ip route get 1.1.1.1
cmdbox ss -tlnp                                  # who is listening, on which port
cmdbox tree -L 2 -h; cmdbox watch -d -n1 'ls -l'
cmdbox sha512sum -c SHA512SUMS                   # also sha224sum, sha384sum, b2sum
```

There are also `xxd`, `strings`, `shuf`, `column`, `nc`, `flock` and `setsid`. `tar`, `patch`, `jq`, `zstd`, `ip` and `ss` are written from scratch and compared with the originals; [COMPATIBILITY.md](COMPATIBILITY.md) lists what is missing.

### 🗜️ Archives: zip, unzip, unrar (Windows-friendly names)

```sh
cmdbox unzip archive.zip                 # names from Japanese Windows (CP932/Shift_JIS) are detected automatically
cmdbox unzip -O sjis -d out archive.zip  # or pick the charset: auto, utf-8, cp932/sjis, euc-jp, cp437, latin1
cmdbox zip -r backup.zip dir             # UTF-8 names (default); --charset cp932 for old Windows tools
cmdbox unrar x archive.rar dest/         # RAR 5.x/7.x and RAR 2.9-4.x (LZ, PPMd, filters); l/lb/t/p/e also work
```

ZIP names are decoded as UTF-8 flag → Info-ZIP Unicode Path field → `-O` charset → auto-detection (UTF-8, CP932, EUC-JP, CP437), and always written to disk as UTF-8. Unsafe paths (`..`, absolute) are refused. Password-protected archives work with `unzip -P PW`, `unrar x -pPW` (ZipCrypto, WinZip AES, RAR 3/4/5 incl. encrypted headers; the password is asked on the terminal when omitted), and `zip -P PW [--aes256]` creates them. Split ZIPs (`.z01`/`.zip`) and multi-volume RARs (`.part1.rar`, `.rar/.r00`) are read across all volumes. Not supported: RAR 1.x/2.0.

## 🔧 Build for your target

| Target | Command |
|---|---|
| Linux host, static musl | `zig build` |
| 32-bit x86 / i686 | `zig build -Dtarget=x86-linux-musl -Dcpu=pentiumpro` |
| 32-bit ARM hard-float / Cortex-A7 | `zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7` |
| x86-64 debug | `zig build -Dtarget=x86_64-linux-musl -Doptimize=Debug -Dstrip=false` |

**Measured release-build sizes including HTTPS/TLS** (Zig 0.16.0, `ReleaseSmall`, stripped; snapshots, not guaranteed sizes):

| Target | Bytes | Approximate size |
|---|---:|---:|
| x86_64-linux-musl | 2,869,216 | 2,802 KiB |
| x86-linux-musl / i686 | 3,020,908 | 2,951 KiB |
| arm-linux-musleabihf / Cortex-A7 | 2,981,336 | 2,912 KiB |

Inspect the generated executable with `file zig-out/bin/cmdbox`, `readelf -l zig-out/bin/cmdbox`, and `readelf -d zig-out/bin/cmdbox` to check ELF class, interpreter, and dynamic dependencies. Running a 32-bit x86 binary on an x86-64 Linux machine requires the kernel to support IA32 execution, and such a binary is killed with `SIGSYS` (logged as `fatal signal 31`) inside systemd units that set `SystemCallArchitectures=native`, such as udev rule helpers. Install the package that matches the host architecture. ARM runtime behavior should be checked on the target device.

## 📦 RPM packages and BusyBox migration

```sh
make rpm                         # host-architecture static RPM and SRPM (default)
make rpm RPM_ARCH=i686            # choose another RPM architecture
make srpm                        # source RPM only
make source                      # source archive only
make rpm RPM_TOPDIR=/absolute/path
```

`make rpm` uses `cmdbox.spec`. Source archives are **`.tar.bz2`**, and both the binary RPM
and SRPM use **bzip2 payload compression**. Artifacts are in `rpmbuild/SOURCES/`,
`rpmbuild/SRPMS/`, and `rpmbuild/RPMS/<arch>/`.
Zig 0.16.x, rpmbuild, Python 3, binutils, bzip2, gzip and the GNU comparison tools are required.
The direct helper `./package.sh --target x86_64` builds the same package for an explicit architecture.

The package declares `Provides: busybox` and `Obsoletes: busybox < 2.0`.
Its single executable is `/usr/bin/cmdbox`, with `/bin/busybox` as a compatible dispatch entry point.
HTTP/HTTPS downloads are implemented in Zig and advertised through `Provides: wget`.
`cmdbox curl` is a curl-style client for HTTP, HTTPS, FTP (passive; RETR/LIST/NLST/STOR/REST) and `file://`: redirects, Basic auth, proxy/CONNECT, cookie jars (`-b/-c`), `-F` multipart, `--data-urlencode`, `--json`, `--compressed` (gzip/deflate), `-C` resume, `-z`, `-R`, `-w`, `--retry`, progress meter, `--fail-with-body`. HTTP/2 flags are accepted but HTTP/1.1 is used; client certificates, SOCKS and other protocols are not supported.
**IPv6:** `ping`, `traceroute`, `nslookup`, `telnet`, `whois`, `rdate`, `ntpd`, `ftpput`, `wget` and `curl` work over IPv4 and IPv6 (`-4` / `-6` choose one in `ping`, `traceroute`, `telnet`, `wget` and `curl`; `ping6` and `traceroute6` are applets too). Link-local addresses take a zone, as in `ping fe80::1%eth0` or `ping -I eth0 fe80::1`. `route -6` lists, adds and deletes IPv6 routes. `arping` and the DHCP applets are IPv4 only.
HTTPS uses the system PEM CA bundle or `--ca-certificate`, without an external download command.

All 146 legacy command paths replace the existing commands.
If GNU or other packages also own these paths, RPM requires explicit file replacement.
Check the transaction with `rpm -Uvh --test --replacefiles rpmbuild/RPMS/x86_64/cmdbox-0.4.0-b1.x86_64.rpm`.
`make rpm` builds packages without installing them.

Legacy command paths follow the reference package `busybox-1.22.1-b2.i686`:

| Directory | Link target |
|---|---|
| `/bin/<applet>` | `busybox` |
| `/sbin/<applet>` | `../bin/busybox` |
| `/usr/bin/<applet>`, `/usr/sbin/<applet>` | `../../bin/busybox` |

Only implemented commands are linked. All applets are also accessible under
`/usr/libexec/cmdbox/`, including commands that the reference BusyBox package did not own.
The layout is checked with both separate and merged `/usr` directories. The executable is not setuid.

All 146 command paths of the reference package have an applet, but not every option of each is
implemented (`vi` is a minimal visual editor). Review the remaining differences in
[COMPATIBILITY.md](COMPATIBILITY.md) before upgrading. Options are based on standard GNU/util-linux/procps tools, not BusyBox-specific syntax.

## 🧪 Test behavior—not just size

cmdbox compares supported behavior with standard utilities across output, exit status, filesystem semantics, and terminal handling:

```sh
python3 tests/compat.py zig-out/bin/cmdbox
python3 tests/gnu_compat.py zig-out/bin/cmdbox
python3 tests/fs_compat.py zig-out/bin/cmdbox
python3 tests/color_compat.py zig-out/bin/cmdbox
python3 tests/temp_compat.py zig-out/bin/cmdbox
python3 tests/extended_compat.py zig-out/bin/cmdbox
python3 tests/compression_compat.py zig-out/bin/cmdbox
python3 tests/wget_compat.py zig-out/bin/cmdbox
sudo python3 tests/ipv6_compat.py zig-out/bin/cmdbox
python3 tests/package_layout.py
```

Tests cover output and exit codes; file contents, permissions, links, and attributes; ANSI byte sequences; and automatic color detection via a pseudo-terminal (PTY). RPM `%check` also runs comparison tests on x86. Shared-library dependency checks are performed for all build targets; ARM execution needs separate device validation. Privileged operations such as `mount` and `reboot` are **not** executed by the comparison tests.

For the actual supported commands, option coverage, and differences, consult **[COMPATIBILITY.md](COMPATIBILITY.md)** and run `cmdbox --list`.

## 🤝 Contributing

Reports of compatibility differences are especially helpful. When reporting a problem, please include the `cmdbox` command, the GNU/reference behavior you expected, the actual output and exit status, the target architecture, and your Zig version. Reproducible test cases make fixes easier to verify.

## 📜 License

Source code: **[Mozilla Public License 2.0 (MPL-2.0)](LICENSE)**. The notification for statically linked musl is included in [`LICENSE.musl`](LICENSE.musl).

---

**cmdbox** — familiar Linux commands, a compact static binary, and compatibility you can test. 🧰
