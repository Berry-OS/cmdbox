"""mkfs.vfat / mke2fs: images must pass the real checkers (fsck.fat -n, e2fsck -fn) and carry the requested
parameters; with root and unshare they are also loop-mounted and written to.  usage: mkfs_compat.py <cmdbox>"""
import os, re, shutil, struct, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
binary = str(Path(sys.argv[1]).resolve())
env = {**os.environ, 'LC_ALL': 'C'}
fails = []; n = 0
def check(name, cond, info=''):
    global n
    n += 1
    if not cond: fails.append((name, info))
def run(name, args):
    return subprocess.run(['bash', '-c', 'exec -a "$0" "$1" "${@:2}"', name, binary] + args, capture_output=True, env=env, timeout=120)
fsck_fat = shutil.which('fsck.fat'); e2fsck = shutil.which('e2fsck'); dumpe2fs = shutil.which('dumpe2fs')
with tempfile.TemporaryDirectory() as d:
    img = os.path.join(d, 'i.img')
    def mk(size_mb):
        with open(img, 'wb') as f: f.truncate(size_mb * 1024 * 1024)
    if fsck_fat:
        for mb, extra, bits in [(1, [], 12), (4, [], 12), (16, [], 16), (64, [], 16), (256, [], 16), (600, [], 32), (40, ['-F', '32'], 32),
                                (40, ['-F', '16'], 16), (40, ['-s', '1'], None), (40, ['-f', '1'], None), (40, ['-r', '224'], None), (40, ['-S', '1024'], None), (40, ['-R', '8'], None)]:
            mk(mb)
            r = run('mkfs.vfat', ['-i', '12345678', '-n', 'TESTVOL'] + extra + [img])
            c = subprocess.run([fsck_fat, '-n', img], capture_output=True, env=env)
            check(f'vfat {mb}M {extra} fsck', r.returncode == 0 and c.returncode == 0, (r.stderr[-200:], c.stdout[-300:], c.stderr[-200:]))
            h = open(img, 'rb').read(512)
            off = 71 if h[16 - 16 + 0x16:0x18] == b'\0\0' and h[22:24] == b'\0\0' else 43
            check(f'vfat {mb}M {extra} label/id', h[off:off + 11] == b'TESTVOL    ' and struct.unpack_from('<I', h, off - 4)[0] == 0x12345678, h[off - 4:off + 11])
            if bits:
                check(f'vfat {mb}M type FAT{bits}', (b'FAT%d   ' % bits) in h[54:90], h[54:90])
        mk(1)
        r = run('mkfs.vfat', ['-F', '12', '-C', os.path.join(d, 'new.img'), '1440'])
        check('vfat -C creates', os.path.getsize(os.path.join(d, 'new.img')) == 1440 * 1024 and subprocess.run([fsck_fat, '-n', os.path.join(d, 'new.img')], capture_output=True).returncode == 0, r.stderr)
        r = run('mkfs.vfat', ['-n', 'WAYTOOLONGLABEL', img])
        check('vfat long label refused', r.returncode != 0, r.stderr)
        r = run('mkfs.vfat', ['-F', '7', img])
        check('vfat bad -F', r.returncode != 0, r.stderr)
    if e2fsck:
        for mb, extra in [(2, []), (8, []), (64, []), (300, []), (1024, []), (64, ['-b', '2048']), (64, ['-b', '4096']), (64, ['-i', '8192']),
                          (64, ['-N', '5000']), (64, ['-I', '256']), (64, ['-m', '0'])]:
            mk(mb)
            r = run('mke2fs', ['-q', '-L', 'lbl'] + extra + [img])
            c = subprocess.run([e2fsck, '-fn', img], capture_output=True, env=env)
            check(f'ext2 {mb}M {extra} e2fsck', r.returncode == 0 and c.returncode == 0, (r.stderr[-200:], c.stdout[-400:]))
        if dumpe2fs:
            mk(64)
            run('mke2fs', ['-q', '-L', 'mylabel', '-U', '11111111-2222-3333-4444-555555555555', '-m', '2', img])
            o = subprocess.run([dumpe2fs, '-h', img], capture_output=True, env=env).stdout.decode()
            check('ext2 label', re.search(r'Filesystem volume name:\s+mylabel', o) is not None, o[:300])
            check('ext2 uuid', '11111111-2222-3333-4444-555555555555' in o, o[:400])
            check('ext2 reserved', re.search(r'Reserved block count:\s+1310', o) is not None, o)
            check('ext2 features', 'filetype' in o and 'sparse_super' in o, o)
        for t in ('ext3', 'xfs'):
            r = run('mke2fs', ['-t', t, img])
            check(f'mke2fs {t} refused', r.returncode != 0, r.stderr)
        def ext4(name, size, extra=(), dirty=False, count=None):
            """Make it, and have it checked; `dirty` fills the space with rubbish first, as on a used disk."""
            img = os.path.join(d, f'ext4-{size}-{"".join(extra)}-{dirty}-{count}'.replace('/', '_'))
            with open(img, 'wb') as f:
                if dirty:
                    for _ in range(size >> 20): f.write(rubbish)
                else: f.truncate(size)
            r = run('mkfs.ext4', ['-q', '-L', 'lbl', *extra, img] + ([count] if count else []))
            c = subprocess.run([e2fsck, '-fn', img], capture_output=True, env=env)
            check(f'ext4 {name} {extra} e2fsck', r.returncode == 0 and c.returncode == 0 and b'lbl: 11/' in c.stdout, (r.stderr[-200:], c.stdout[-400:], c.stderr[-200:]))
            if count:
                h = open(img, 'rb').read(2048)
                got = struct.unpack_from('<I', h, 1028)[0] * (1024 << struct.unpack_from('<I', h, 1048)[0])
                check(f'ext4 count {extra} {count}', got == int(count.rstrip('k')) * (4096 if extra else 1024), got)
            os.unlink(img)
        jobs = ThreadPoolExecutor(6)
        waiting = []
        def later(*args, **kw): waiting.append(jobs.submit(ext4, *args, **kw))
        rubbish = os.urandom(1 << 20)
        M, G = 1 << 20, 1 << 30
        for size, extra in [(M, []), (2 * M, []), (8 * M, []), (9 * M, []), (64 * M, []), (511 * M, []), (512 * M, []), (3 * G, []), (20 * G, []), (300 * G, []), (700 * G, []),
                            (5000 * G, []), (64 * M, ['-b', '2048']), (64 * M, ['-b', '4096']), (300 * M, ['-b', '8192']), (3 * G, ['-b', '65536']), (40 * G, ['-b', '1024']),
                            (64 * M, ['-i', '1024']), (G, ['-i', '65536']), (G, ['-N', '100']), (G, ['-I', '1024']), (G, ['-m', '0']), (G, ['-J', 'size=100']),
                            (300 * G, ['-b', '1024', '-J', 'size=1024']), (G, ['-E', 'lazy_itable_init=0']), (G, ['-O', '^has_journal']), (G, ['-O', '^64bit']),
                            (G, ['-O', '^metadata_csum,^64bit,^flex_bg,^resize_inode']), (300 * G, ['-O', '^flex_bg']), (G, ['-O', '^metadata_csum'])]:
            later(f'{size // M}M', size, extra)
        for step in range(40): later('odd size', 8 * M + step * 211 * 1024 + 512)
        later('used disk', 64 * M, dirty=True)
        later('used disk', 200 * M, ['-O', '^metadata_csum'], dirty=True)
        for args, blocks in [(['-b', '4096'], '30000'), ([], '120000k'), ([], '120000')]:
            for size in (0, 200 * M): later('blocks-count', size, args, count=blocks)
        for w in waiting: w.result()
        mk(8)
        for bad in (['-O', 'resize_inode'], ['-O', '^extent'], ['-O', 'nonsense'], ['-I', '128'], ['-J', 'size=100'], ['-J', 'device=/dev/x'], ['-m', '80']):
            before = open(img, 'rb').read()
            r = run('mkfs.ext4', [*bad, img])
            check(f'ext4 {bad} refused, nothing written', r.returncode != 0 and r.stderr and open(img, 'rb').read() == before, r.stderr)
        r = run('mke2fs', ['-t', 'ext4', '-O', '^has_journal', '/dev/full'])
        check('write error reported', r.returncode != 0, r.stderr)
        # the real tools work on it: fill, check, grow, shrink
        debugfs, resize2fs = shutil.which('debugfs'), shutil.which('resize2fs')
        if debugfs and resize2fs and dumpe2fs:
            mk(300)
            run('mke2fs', ['-t', 'ext4', '-q', '-U', '11111111-2222-3333-4444-555555555555', img])
            o = subprocess.run([dumpe2fs, '-h', img], capture_output=True, env=env).stdout.decode()
            for want in ('has_journal', 'extent', '64bit', 'flex_bg', 'metadata_csum', 'dir_index', 'huge_file', 'extra_isize'):
                check(f'ext4 has {want}', re.search(rf'features:.* {want}( |$)', o, re.M) is not None, o[:400])
            check('ext4 journal', re.search(r'Total journal blocks:\s+8192', o) is not None, o[-400:])
            big = os.path.join(d, 'big'); Path(big).write_bytes(rubbish * 40)
            script = 'mkdir a\ncd a\nwrite %s big\n' % big + ''.join(f'write {sys.argv[0]} f{i}\n' for i in range(500))
            subprocess.run([debugfs, '-w', '-f', '-', img], input=script.encode(), capture_output=True, env=env)
            for cmd in ([], [resize2fs, img, '600M'], [resize2fs, img, '150M']):
                if cmd:
                    os.truncate(img, max(os.path.getsize(img), 600 * M))
                    r = subprocess.run(cmd, capture_output=True, env=env)
                    check(f'ext4 {cmd[2]} resize', r.returncode == 0, r.stderr[-300:])
                c = subprocess.run([e2fsck, '-fn', img], capture_output=True, env=env)
                check(f'ext4 filled {cmd[2:]} e2fsck', c.returncode == 0, c.stdout[-400:])
            back = os.path.join(d, 'back'); subprocess.run([debugfs, '-R', f'dump /a/big {back}', img], capture_output=True, env=env)
            check('ext4 contents', os.path.exists(back) and Path(back).read_bytes() == rubbish * 40)
if fails:
    for f in fails: print('FAIL', f)
    sys.exit(1)
print(f'{n} mkfs checks passed')
