#!/usr/bin/env python3
"""Deterministic migration layout; never depend on the build host's RPM DB."""
import argparse
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parent.parent

def applets():
    return re.findall(r'^\s*a\("([^"]+)"', (ROOT/'src/main.zig').read_text(), re.M)

def reference_paths():
    return [line for line in (ROOT/'packaging/busybox-paths.list').read_text().splitlines()
            if line and not line.startswith('#')]

# The shells replace those of the bash and zsh packages. Everything else
# reaches them through these paths, with merged and with separate /usr.
SHELLS = ['/bin/bash', '/bin/sh', '/bin/zsh']

# Packages whose commands cmdbox takes over: version whose interface the applets
# follow, bound of the Obsoletes, commands. A package belongs here only if all it
# is used for works; commands that are lost are listed in COMPATIBILITY.md.
REPLACED = {
    'bzip2': ('1.0.8', '2', 'bunzip2 bzcat bzcmp bzdiff bzegrep bzfgrep bzgrep bzip2 bzip2recover bzless bzmore'),
    'cpio': ('2.15', '3', 'cpio'),
    'curl': ('8.18.0', '9', 'curl'),
    'findutils': ('1:4.10.0', '1:5', 'find xargs'),
    'gawk': ('5.3.2', '6', 'awk gawk'),
    'grep': ('3.12', '4', 'egrep fgrep grep'),
    'gzip': ('1.14', '2', 'gunzip gzexe gzip zcat zcmp zdiff zegrep zfgrep zforce zgrep zless zmore znew'),
    'jq': ('1.8.1', '2', 'jq'),
    'netcat': ('1.237', '2', 'nc netcat'),
    'patch': ('2.8', '3', 'patch'),
    'ripgrep': ('14.1.1', '16', 'rg'),
    'sed': ('4.9', '5', 'sed'),
    'tar': ('2:1.35', '2:2', 'gtar tar'),
    'telnet': ('1:0.17', '1:1', 'telnet'),
    'time': ('1.9', '2', 'time'),
    'tree': ('2.2.1', '3', 'tree'),
    'unrar': ('7.0', '8', 'unrar'),
    'unzip': ('6.0', '7', 'funzip unzip zipgrep zipinfo'),
    'which': ('2.25', '3', 'which'),
    'xxd': ('2:9.2', '2:10', 'xxd'),
    'xz': ('1:5.8.2', '1:6', 'unxz xz xzcat xzcmp xzdec xzdiff xzegrep xzfgrep xzgrep xzless xzmore'),
    'zip': ('3.0', '4', 'zip'),
    'zstd': ('1.5.7', '2', 'pzstd unzstd zstd zstdcat zstdgrep zstdless zstdmt'),
}

def replaced_paths():
    """The commands of REPLACED that no path of the reference has yet."""
    known = {path.rsplit('/',1)[1] for path in SHELLS + reference_paths()}
    return ['/usr/bin/' + name for _, _, names in REPLACED.values()
            for name in names.split() if name not in known]

def spec_lines():
    """What cmdbox.spec has to say about REPLACED."""
    lines = []
    for package, (version, bound, names) in REPLACED.items():
        lines += [f'Provides: {package} = {version}-%{{release}}',
                  f'Provides: {package}%{{?_isa}} = {version}-%{{release}}',
                  f'Obsoletes: {package} < {bound}']
        lines += ['Provides: ' + ', '.join(f'{d}/{n}' for n in names.split() for d in ('/bin', '/usr/bin'))]
    return lines

def layout():
    names = set(applets())
    return [(path, path.rsplit('/',1)[1]) for path in SHELLS + reference_paths() + replaced_paths()
            if path.rsplit('/',1)[1] in names]

def report():
    names=set(applets())
    unsupported=[path for path in reference_paths() if path.rsplit('/',1)[1] not in names]
    return ('# BusyBox package migration\n\n'
            'Reference: busybox-1.22.1-b2.i686.\n'
            f'{len(layout()) - len(SHELLS) - len(replaced_paths())} legacy command paths are supplied by cmdbox; '
            f'{len(unsupported)} legacy commands are not implemented.\n\n'
            'Obsoleting BusyBox removes the following commands unless another package supplies them.\n'
            'This package does not advertise unimplemented DHCP capabilities.\n\n'
            + ''.join(f'- `{path}`\n' for path in unsupported))

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--applets',action='store_true')
    parser.add_argument('--report',action='store_true')
    parser.add_argument('--spec',action='store_true')
    args=parser.parse_args()
    if args.applets:
        print('\n'.join(applets()))
    elif args.spec:
        print('\n'.join(spec_lines()))
    elif args.report:
        print(report(),end='')
    else:
        for path,name in layout():
            print(f'{path}\t{name}')

if __name__=='__main__':
    main()
