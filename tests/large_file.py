# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""Files beyond 2 and 4 GiB, which 32-bit builds have to ask for. The files are holes: no disk space needed."""
import os, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

from reftools import Checks

t = Checks('large files', sys.argv[1])
G = 1 << 30
AT = 4 * G + 500 * 1000 * 1000
SIZE = AT + 19
cases = [
    ('wc -c < f', f'{SIZE}\n'),
    ('wc -l f', '7 f\n'),
    ('head -c 5 f', 'first'),
    ('head -n 1 f', 'first\n'),
    ('tail -c 9 f', 'last two\n'),
    ('tail -n 2 f', 'last one\nlast two\n'),
    (f'tail -c +{AT + 2} f', 'last one\nlast two\n'),
    ('tac f | head -n 2', 'last two\nlast one\n'),
    ('cat f | wc -c', f'{SIZE}\n'),
    ('cat < f | tail -c 9', 'last two\n'),
    ('cmp f g', f'f g differ: byte {AT + 9}, line 6\n'),
    (f'od -A d -j {AT + 1} -N 4 -c f', f'{AT + 1}   l   a   s   t\n{AT + 5}\n'),
    (f'dd if=f bs=1 skip={AT + 1} count=8 status=none', 'last one'),
    (f'dd if=f of=$T/a bs=1M skip=4572 seek=4572 status=none; stat -c %s $T/a; tail -n 1 $T/a', f'{SIZE}\nlast two\n'),
    (f'echo hi | dd of=$T/a bs=1 seek={AT} status=none; stat -c %s $T/a', f'{AT + 3}\n'),
    ('truncate -s 5G $T/a; truncate -s -1 $T/a; stat -c %s $T/a', f'{5 * G - 1}\n'),
    ('truncate -s 3G $T/a; echo more >> $T/a; tail -n 1 $T/a | tail -c 5; stat -c %s $T/a', f'more\n{3 * G + 5}\n'),
    ('truncate -s 3G $T/a; echo x | tee -a $T/a; stat -c %s $T/a', f'x\n{3 * G + 2}\n'),
    ('cp --sparse=always f $T/a; cmp f $T/a && echo same', 'same\n'),
    ('tar -cSf $T/a f; mkdir $T/x; tar -xSf $T/a -C $T/x; cmp f $T/x/f && echo same', 'same\n'),
    ('tar -cf - f | tar -xOf - | tail -c 9', 'last two\n'),
    ('gzip -1c f | gzip -dc | tail -c 9', 'last two\n'),
    ('zstd -q -1 -c f | zstd -dc | tail -c 9', 'last two\n'),
    ('find . -maxdepth 1 -name f -size +4G', './f\n'),
    ('cksum f | cut -d" " -f2', f'{SIZE}\n'),
    ('truncate -s 3G $T/a; mke2fs -q -t ext4 $T/a && stat -c %s $T/a', f'{3 * G}\n'),
    ('truncate -s 3G $T/a; mkfs.vfat $T/a >/dev/null 2>&1; echo $?', '0\n'),
    ('yes 123456789012345678901234567890123456789012345678901234567890123 | head -c 4400000000 | { cat; echo last; } | grep -b last', '4400000000:last\n'),
    ('yes 123456789012345678901234567890123456789012345678901234567890123 | head -c 4400000000 | { cat; echo last; } | rg -b last', '4400000000:last\n'),
    ('strings -t d f', f'      0 first\n      6 line\n{5 * G // 2 + 1} middle\n{AT + 1} last one\n{AT + 10} last two\n'),
    ('xz -0 -c f > $T/a; xz -l $T/a | grep -o "4572.8 MiB"; xz -dc $T/a | tail -c 9', '4572.8 MiB\nlast two\n'),
    ('lzma -0c f | lzma -dc | tail -c 9', 'last two\n'),
    ('cp --sparse=always f $T/a; diff f $T/a && echo same', 'same\n'),
    ('diff f g', 'Binary files f and g differ\n'),
    # long lines, so that there is something to compare behind 4 GiB
    ('diff -a h i | tr -d "\\0"; diff -qa h i', '70c70\n< 69\n---\n> xx\nFiles h and i differ\n'),
    ('diff -au1 h i | tail -n +3 | tr -d "\\0"', '@@ -69,3 +69,3 @@\n 68\n-69\n+xx\n 70\n'),
    ('sort -cns h && echo sorted', 'sorted\n'),
    ('sort -m h | tail -n 1 | tr -d "\\0"', '70\n'),
    ('split -n 2 f $T/s; stat -c %s $T/saa; tail -c 9 $T/sab', f'{SIZE // 2 + 1}\nlast two\n'),
    ('shuf -n 70 h | tr -d "\\0" | sort -n | tail -n 1', '70\n'),
    # a line that does not fit into memory is an error, not a crash
    ('sort f; echo $?', '2\n'),
    ('sed -n 1p f >/dev/null; [ $? -gt 0 ] && [ $? -ne 139 ] && echo refused', 'refused\n'),
    ('grep -a last f; [ $? -ne 139 ] && echo no crash', 'no crash\n'),
    ('stat -f -c %T / >/dev/null; echo $?', '0\n'),
    ('df -h / | head -n 1 | cut -c1-20', 'Filesystem      Size\n'),
]
with tempfile.TemporaryDirectory(prefix='cmdbox-large-') as d:
    for name, end in (('f', b'\nlast one\nlast two\n'), ('g', b'\nlast onE\nlast two\n')):
        with open(f'{d}/{name}', 'wb') as f:
            f.write(b'first\nline\n')
            f.seek(5 * G // 2)
            f.write(b'\nmiddle\n')
            f.seek(AT)
            f.write(end)
    for name in 'hi':
        with open(f'{d}/{name}', 'wb') as f:
            for k in range(71):
                f.seek(k * (64 << 20) + 30000000)
                f.write(b'xx\n' if name == 'i' and k == 69 else b'%d\n' % k)
    os.mkdir(d + '/bin')
    for n in ('wc head tail tac cat cmp od dd stat truncate tee cp tar mkdir gzip zstd find cksum cut mke2fs mkfs.vfat yes grep rg sort sed df sh strings xz lzma diff split shuf tr').split():
        os.symlink(t.box, f'{d}/bin/{n}')

    def go(job):
        i, (cmd, want) = job
        os.mkdir(f'{d}/t{i}')
        try:
            p = subprocess.run([t.box, 'sh', '-c', f'ulimit -v 1000000; ulimit -c 0; {cmd}'], cwd=d, stdin=subprocess.DEVNULL, capture_output=True, timeout=100,
                               env={'PATH': d + '/bin', 'LC_ALL': 'C', 'T': f't{i}'})
        except subprocess.TimeoutExpired:
            return 'timeout', ''
        return p.stdout.decode(errors='replace')[:200], p.stderr.decode(errors='replace')[:200]
    with ThreadPoolExecutor(8) as pool:
        for (cmd, want), (out, err) in zip(cases, pool.map(go, enumerate(cases))):
            t.check(out == want, cmd, out, want, err)
t.finish()
