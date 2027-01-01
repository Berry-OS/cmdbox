%global build_date %(TZ=Asia/Tokyo date +%Y%m%d)

# Native RPM architecture selects the Zig target. Use --target i686 for ELF32.
%global debug_package %{nil}
%global _binary_payload w9.bzdio
%global _source_payload w9.bzdio
%global __strip /bin/true
%global _build_id_links none
%global zig_cpu baseline
%ifarch i386
%global zig_cpu i386
%endif
%ifarch i486
%global zig_cpu i486
%endif
%ifarch i586
%global zig_cpu pentium
%endif
%ifarch i686
%global zig_cpu pentiumpro
%endif
%ifarch i386 i486 i586 i686
%global zig_target x86-linux-musl
%else
%ifarch x86_64
%global zig_target x86_64-linux-musl
%else
%ifarch aarch64
%global zig_target aarch64-linux-musl
%else
%ifarch armv7hl armv7hnl
%global zig_target arm-linux-musleabihf
%else
%{error:Unsupported RPM architecture; add an explicit Zig target mapping}
%endif
%endif
%endif
%endif

Name: cmdbox
Version: %{build_date}
Release: b1
Summary: Small static Zig multi-call Unix utilities
License: MPL-2.0 AND MIT AND MIT-Modern-Variant
Source0: %{name}-%{version}.tar.bz2
BuildRequires: zig >= 0.16.0
BuildRequires: zig < 0.17.0
BuildRequires: python3
BuildRequires: binutils
BuildRequires: coreutils
BuildRequires: grep
BuildRequires: sed
BuildRequires: diffutils
BuildRequires: bash
BuildRequires: bzip2
BuildRequires: gzip
BuildRequires: tar
BuildRequires: xz
Requires: filesystem
Recommends: %{name}-zsh-functions = %{version}-%{release}
Provides: busybox = %{version}-%{release}
Provides: bash, wget, curl, awk, gawk, cpio, grep, gzip, sed, which, zip, unzip, unrar
Obsoletes: busybox < 2.0
# /bin/bash, /bin/sh and /bin/zsh are cmdbox. The versions are those whose
# interfaces the applets follow.
Provides: bash = 5.2.37-%{release}
Provides: zsh = 5.9-%{release}
Provides: /bin/sh, /usr/bin/sh, /bin/bash, /usr/bin/bash, /bin/zsh, /usr/bin/zsh
Obsoletes: bash < 6
Obsoletes: zsh < 6
# Packages cmdbox stands in for; written by packaging/layout.py --spec.
Provides: webclient, curl-full = 8.18.0-%{release}, curl-minimal = 8.18.0-%{release}
Obsoletes: curl-minimal < 9
Provides: bzip2 = 1.0.8-%{release}
Provides: bzip2%{?_isa} = 1.0.8-%{release}
Obsoletes: bzip2 < 2
Provides: /bin/bunzip2, /usr/bin/bunzip2, /bin/bzcat, /usr/bin/bzcat, /bin/bzcmp, /usr/bin/bzcmp, /bin/bzdiff, /usr/bin/bzdiff, /bin/bzegrep, /usr/bin/bzegrep, /bin/bzfgrep, /usr/bin/bzfgrep, /bin/bzgrep, /usr/bin/bzgrep, /bin/bzip2, /usr/bin/bzip2, /bin/bzip2recover, /usr/bin/bzip2recover, /bin/bzless, /usr/bin/bzless, /bin/bzmore, /usr/bin/bzmore
Provides: cpio = 2.15-%{release}
Provides: cpio%{?_isa} = 2.15-%{release}
Obsoletes: cpio < 3
Provides: /bin/cpio, /usr/bin/cpio
Provides: curl = 8.18.0-%{release}
Provides: curl%{?_isa} = 8.18.0-%{release}
Obsoletes: curl < 9
Provides: /bin/curl, /usr/bin/curl
Provides: findutils = 1:4.10.0-%{release}
Provides: findutils%{?_isa} = 1:4.10.0-%{release}
Obsoletes: findutils < 1:5
Provides: /bin/find, /usr/bin/find, /bin/xargs, /usr/bin/xargs
Provides: gawk = 5.3.2-%{release}
Provides: gawk%{?_isa} = 5.3.2-%{release}
Obsoletes: gawk < 6
Provides: /bin/awk, /usr/bin/awk, /bin/gawk, /usr/bin/gawk
Provides: grep = 3.12-%{release}
Provides: grep%{?_isa} = 3.12-%{release}
Obsoletes: grep < 4
Provides: /bin/egrep, /usr/bin/egrep, /bin/fgrep, /usr/bin/fgrep, /bin/grep, /usr/bin/grep
Provides: gzip = 1.14-%{release}
Provides: gzip%{?_isa} = 1.14-%{release}
Obsoletes: gzip < 2
Provides: /bin/gunzip, /usr/bin/gunzip, /bin/gzexe, /usr/bin/gzexe, /bin/gzip, /usr/bin/gzip, /bin/zcat, /usr/bin/zcat, /bin/zcmp, /usr/bin/zcmp, /bin/zdiff, /usr/bin/zdiff, /bin/zegrep, /usr/bin/zegrep, /bin/zfgrep, /usr/bin/zfgrep, /bin/zforce, /usr/bin/zforce, /bin/zgrep, /usr/bin/zgrep, /bin/zless, /usr/bin/zless, /bin/zmore, /usr/bin/zmore, /bin/znew, /usr/bin/znew
Provides: jq = 1.8.1-%{release}
Provides: jq%{?_isa} = 1.8.1-%{release}
Obsoletes: jq < 2
Provides: /bin/jq, /usr/bin/jq
Provides: netcat = 1.237-%{release}
Provides: netcat%{?_isa} = 1.237-%{release}
Obsoletes: netcat < 2
Provides: /bin/nc, /usr/bin/nc, /bin/netcat, /usr/bin/netcat
Provides: patch = 2.8-%{release}
Provides: patch%{?_isa} = 2.8-%{release}
Obsoletes: patch < 3
Provides: /bin/patch, /usr/bin/patch
Provides: ripgrep = 14.1.1-%{release}
Provides: ripgrep%{?_isa} = 14.1.1-%{release}
Obsoletes: ripgrep < 16
Provides: /bin/rg, /usr/bin/rg
Provides: sed = 4.9-%{release}
Provides: sed%{?_isa} = 4.9-%{release}
Obsoletes: sed < 5
Provides: /bin/sed, /usr/bin/sed
Provides: tar = 2:1.35-%{release}
Provides: tar%{?_isa} = 2:1.35-%{release}
Obsoletes: tar < 2:2
Provides: /bin/gtar, /usr/bin/gtar, /bin/tar, /usr/bin/tar
Provides: telnet = 1:0.17-%{release}
Provides: telnet%{?_isa} = 1:0.17-%{release}
Obsoletes: telnet < 1:1
Provides: /bin/telnet, /usr/bin/telnet
Provides: time = 1.9-%{release}
Provides: time%{?_isa} = 1.9-%{release}
Obsoletes: time < 2
Provides: /bin/time, /usr/bin/time
Provides: tree = 2.2.1-%{release}
Provides: tree%{?_isa} = 2.2.1-%{release}
Obsoletes: tree < 3
Provides: /bin/tree, /usr/bin/tree
Provides: unrar = 7.0-%{release}
Provides: unrar%{?_isa} = 7.0-%{release}
Obsoletes: unrar < 8
Provides: /bin/unrar, /usr/bin/unrar
Provides: unzip = 6.0-%{release}
Provides: unzip%{?_isa} = 6.0-%{release}
Obsoletes: unzip < 7
Provides: /bin/funzip, /usr/bin/funzip, /bin/unzip, /usr/bin/unzip, /bin/zipgrep, /usr/bin/zipgrep, /bin/zipinfo, /usr/bin/zipinfo
Provides: which = 2.25-%{release}
Provides: which%{?_isa} = 2.25-%{release}
Obsoletes: which < 3
Provides: /bin/which, /usr/bin/which
Provides: xxd = 2:9.2-%{release}
Provides: xxd%{?_isa} = 2:9.2-%{release}
Obsoletes: xxd < 2:10
Provides: /bin/xxd, /usr/bin/xxd
Provides: xz = 1:5.8.2-%{release}
Provides: xz%{?_isa} = 1:5.8.2-%{release}
Obsoletes: xz < 1:6
Provides: /bin/unxz, /usr/bin/unxz, /bin/xz, /usr/bin/xz, /bin/xzcat, /usr/bin/xzcat, /bin/xzcmp, /usr/bin/xzcmp, /bin/xzdec, /usr/bin/xzdec, /bin/xzdiff, /usr/bin/xzdiff, /bin/xzegrep, /usr/bin/xzegrep, /bin/xzfgrep, /usr/bin/xzfgrep, /bin/xzgrep, /usr/bin/xzgrep, /bin/xzless, /usr/bin/xzless, /bin/xzmore, /usr/bin/xzmore
Provides: zip = 3.0-%{release}
Provides: zip%{?_isa} = 3.0-%{release}
Obsoletes: zip < 4
Provides: /bin/zip, /usr/bin/zip
Provides: zstd = 1.5.7-%{release}
Provides: zstd%{?_isa} = 1.5.7-%{release}
Obsoletes: zstd < 2
Provides: /bin/pzstd, /usr/bin/pzstd, /bin/unzstd, /usr/bin/unzstd, /bin/zstd, /usr/bin/zstd, /bin/zstdcat, /usr/bin/zstdcat, /bin/zstdgrep, /usr/bin/zstdgrep, /bin/zstdless, /usr/bin/zstdless, /bin/zstdmt, /usr/bin/zstdmt
# No blanket Provides for utilities whose full interfaces are not implemented.

%description
A statically linked multi-call executable written in Zig, using musl for
POSIX regular expressions, locale handling and memory allocation.
Run cmdbox APPLET or busybox APPLET. Supported legacy applet paths are
installed in /bin, /sbin, /usr/bin and /usr/sbin, matching the replaced RPM.
All applets are also available in /usr/libexec/cmdbox.
Compatibility is tested against GNU coreutils, grep, sed, diffutils and sh.
See COMPATIBILITY.md for implemented interfaces and remaining differences.
This package also replaces bash and zsh: /bin/sh, /bin/bash and /bin/zsh are
links to it, and zsh is the login shell of accounts that are created later.
The small functions of zsh 5.9 (history search, zmv, zargs, zcalc, cdr, ...) are
in the program; all of them, with the completions, are in the package
cmdbox-zsh-functions.
The commands of bzip2, cpio, curl, findutils, gawk, grep, gzip, jq, netcat,
patch, ripgrep, sed, tar, telnet, time, tree, unrar, unzip, which, xxd, xz, zip
and zstd are links to it as well, and those packages are obsoleted.
This package replaces BusyBox. BUSYBOX-MIGRATION.md lists legacy commands
that are not yet implemented. HTTPS downloads use the system CA bundle.

%package zsh-functions
Summary: Functions of zsh 5.9: completion, prompts, widgets
License: MIT-Modern-Variant
BuildArch: noarch
Requires: zsh

%description zsh-functions
The shell functions that come with zsh 5.9, unchanged: compinit and the
completions of about 900 commands, vcs_info, prompt themes and widgets.
The zsh of cmdbox works without them and has the small ones itself, but then it
completes only the names of files, commands and variables. Four files under the GPL are left out
(_darcs, _osc, _qdbus and _zypper).

%prep
%setup -q

%build
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache"
zig build -Dtarget=%{zig_target} -Dcpu=%{zig_cpu} -Doptimize=ReleaseSmall -Dstrip=true --prefix "$PWD/rpm-out" -j%{_smp_build_ncpus}
# Generate layout from source rather than executing a cross-built binary.
python3 packaging/layout.py --applets > applets.list
python3 packaging/layout.py > applets.layout
python3 packaging/layout.py --report > BUSYBOX-MIGRATION.md

%install
install -Dpm755 rpm-out/bin/cmdbox %{buildroot}%{_bindir}/cmdbox
mkdir -p %{buildroot}/bin %{buildroot}/sbin %{buildroot}/usr/bin %{buildroot}/usr/sbin
# One executable. The legacy entry point dispatches applets too.
ln -s %{_bindir}/cmdbox %{buildroot}/bin/busybox
printf '/bin/busybox\n' > rpm-files.list
while read -r path applet; do
    case "$path" in
        /bin/*) target=busybox ;;
        /sbin/*) target=../bin/busybox ;;
        /usr/bin/*|/usr/sbin/*) target=../../bin/busybox ;;
        *) echo "Invalid applet path: $path" >&2; exit 1 ;;
    esac
    ln -s "$target" "%{buildroot}$path"
    printf '%%s\n' "$path" >> rpm-files.list
done < applets.layout
mkdir -p %{buildroot}%{_libexecdir}/cmdbox
while IFS= read -r applet; do
    ln -s ../../bin/cmdbox "%{buildroot}%{_libexecdir}/cmdbox/$applet"
done < applets.list

for file in zprofile zshrc skel/.zshrc skel/.bashrc skel/.bash_profile; do
    install -Dpm644 packaging/etc/$file %{buildroot}%{_sysconfdir}/$file
done

# compinit, the completions and the other functions of zsh 5.9, unchanged
mkdir -p %{buildroot}%{_datadir}/zsh/5.9 %{buildroot}%{_datadir}/zsh/site-functions
tar --no-same-owner -xJf packaging/zsh/functions.tar.xz -C %{buildroot}%{_datadir}/zsh/5.9
chmod 644 %{buildroot}%{_datadir}/zsh/5.9/functions/*
cp -p packaging/zsh/LICENCE LICENCE.zsh

# After the old bash is gone: its %%postun takes its shells out of /etc/shells.
# In Lua, so that no shell is needed.
%posttrans -p <lua>
local file = io.open('/etc/shells', 'r')
local text = '\n' .. (file and file:read('*a') or '')
if file then file:close() end
if text:sub(-1) ~= '\n' then text = text .. '\n' end
local first = not text:find('\n/bin/zsh\n', 1, true)
local add = ''
for _, shell in ipairs({'/bin/sh', '/bin/bash', '/usr/bin/sh', '/usr/bin/bash', '/bin/zsh', '/usr/bin/zsh'}) do
    if not text:find('\n' .. shell .. '\n', 1, true) then add = add .. shell .. '\n' end
end
if add ~= '' then
    file = io.open('/etc/shells', 'w')
    if file then
        file:write((text .. add):sub(2))
        file:close()
    end
end
-- new accounts get zsh; a later choice of the administrator stays
if first then
    file = io.open('/etc/default/useradd', 'r')
    if file then
        text = file:read('*a')
        file:close()
        local new = text:gsub('SHELL=/bin/bash', 'SHELL=/bin/zsh')
        if new ~= text then
            file = io.open('/etc/default/useradd', 'w')
            if file then
                file:write(new)
                file:close()
            end
        end
    end
end

%check
# ELF structure checks work for every target, even without target emulation.
readelf -h rpm-out/bin/cmdbox
if readelf -l rpm-out/bin/cmdbox | grep -q INTERP; then
    echo 'Unexpected ELF interpreter' >&2
    exit 1
fi
if readelf -d rpm-out/bin/cmdbox | grep -q NEEDED; then
    echo 'Unexpected shared library dependency' >&2
    exit 1
fi
%ifarch i386 i486 i586 i686 x86_64
python3 tests/compat.py rpm-out/bin/cmdbox
python3 tests/gnu_compat.py rpm-out/bin/cmdbox
python3 tests/fs_compat.py rpm-out/bin/cmdbox
python3 tests/chmod_compat.py rpm-out/bin/cmdbox
python3 tests/color_compat.py rpm-out/bin/cmdbox
python3 tests/temp_compat.py rpm-out/bin/cmdbox
python3 tests/sh_compat.py rpm-out/bin/cmdbox
python3 tests/bash_applet.py rpm-out/bin/cmdbox
python3 tests/zsh_compat.py rpm-out/bin/cmdbox
python3 tests/zsh_functions.py rpm-out/bin/cmdbox
python3 tests/gawk_compat.py rpm-out/bin/cmdbox
python3 tests/replace_compat.py rpm-out/bin/cmdbox
python3 tests/curl_options.py rpm-out/bin/cmdbox
python3 tests/package_layout.py
python3 tests/extended_compat.py rpm-out/bin/cmdbox
python3 tests/compression_compat.py rpm-out/bin/cmdbox
python3 tests/wget_compat.py rpm-out/bin/cmdbox
%endif

%files -f rpm-files.list
%license LICENSE LICENSE.musl LICENSE.Zig LICENCE.zsh
#%doc README.md README-ja.md assets COMPATIBILITY.md BUSYBOX-MIGRATION.md
%{_bindir}/cmdbox
%{_libexecdir}/cmdbox/
%config(noreplace) %{_sysconfdir}/zprofile
%config(noreplace) %{_sysconfdir}/zshrc
%config(noreplace) %{_sysconfdir}/skel/.zshrc
%config(noreplace) %{_sysconfdir}/skel/.bashrc
%config(noreplace) %{_sysconfdir}/skel/.bash_profile

%files zsh-functions
%license LICENCE.zsh
%{_datadir}/zsh/

%changelog
* Mon Nov 16 2026 Yuichiro Nakada <berry@berry-lab.net> - 0.3.0-b3
- Build for the host architecture by default; ELF32 on x86_64 is killed by
  SystemCallArchitectures=native in systemd units.

* Mon Nov 16 2026 Yuichiro Nakada <berry@berry-lab.net> - 0.3.0-b2
- Accept combined chmod -Rf options used by RPM setup and cleanup.

* Sun Nov 15 2026 Yuichiro Nakada <berry@berry-lab.net> - 0.3.0-b1
- Add make rpm, bzip2 archives/payloads and BusyBox migration layout.

* Sun Nov 15 2026 Yuichiro Nakada <berry@berry-lab.net> - 0.2.0-1
- Extend GNU command compatibility, shell execution, ANSI escapes and colors.
- Add differential and PTY-based tests to RPM checks.

* Sun Nov 15 2026 Yuichiro Nakada <berry@berry-lab.net> - 0.1.0-1
- Package static Zig utilities with optional root filesystem applet links.
- Create for Berry Linux