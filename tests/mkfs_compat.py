"""mkfs.vfat / mke2fs: images must pass the real checkers (fsck.fat -n, e2fsck -fn) and carry the requested
parameters; with root and unshare they are also loop-mounted and written to.  usage: mkfs_compat.py <cmdbox>"""
import hashlib, inspect, os, pickle, random, re, shutil, socket, stat, struct, subprocess, sys, tempfile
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
# -d: a directory becomes the contents.  Compared as the kernel reads it where it may be mounted, else with debugfs.
def describe(top, lost=True):
    """Everything about the files below `top` that a copy has to keep."""
    out = {}; names = {}
    for where, dirs, files in os.walk(top):
        dirs.sort()
        for name in sorted(dirs + files):
            full = os.path.join(where, name); rel = os.path.relpath(full, top); st = os.lstat(full)
            if not lost and rel == 'lost+found': continue
            what = [oct(st.st_mode), st.st_uid, st.st_gid, st.st_mtime_ns]
            if not os.path.isdir(full) or os.path.islink(full): what += [st.st_nlink, st.st_size, names.setdefault(st.st_ino, rel)]
            else: what.append(st.st_nlink if os.stat(top).st_dev != tmp_dev else None)
            if os.path.islink(full): what.append(os.readlink(full))
            elif os.path.isfile(full): what.append(hashlib.sha256(open(full, 'rb').read()).hexdigest())
            what.append((st.st_rdev, sorted((n, os.getxattr(full, n, follow_symlinks=False)) for n in os.listxattr(full, follow_symlinks=False))))
            out[rel] = what
    return out
def same(a, b):
    strip = lambda t: {k: [x for i, x in enumerate(v) if not (i == 4 and len(v) == 6)] for k, v in t.items()}
    a, b = strip(a), strip(b)
    return [(k, a.get(k), b.get(k)) for k in sorted(a.keys() | b.keys()) if a.get(k) != b.get(k)][:3]
with tempfile.TemporaryDirectory() as d:
    tmp_dev = os.stat(d).st_dev
    src = Path(d, 'src'); src.mkdir(); random.seed(5)
    for size in (0, 1, 1023, 1024, 1025, 4096, 12 * 1024, 12 * 1024 + 1, 300000, 5 << 20): (src / f'f{size}').write_bytes(random.randbytes(size))
    with open(src / 'holes', 'wb') as f:                                        # also holes at the start and the end
        for at in (1 << 20, 70 << 20, 400 << 20, 1 << 30): f.seek(at); f.write(random.randbytes(5000))
        f.truncate((1 << 30) + (9 << 20) + 77)
    with open(src / 'pieces', 'wb') as f:                                       # more extents than one block describes
        for i in range(3000): f.seek(i * 16384); f.write(b'%04d' % i)
    with open(src / 'only-hole', 'wb') as f: f.truncate(12345678)
    (src / 'many').mkdir(); (src / 'd/e/f').mkdir(parents=True); (src / 'lost+found').mkdir(mode=0o711); (src / 'lost+found/x').write_text('x')
    for i in range(3000): (src / 'many' / (f'{i}-' + 'n' * (i % 250))).write_text(str(i))
    for i in range(40): (src / f'd/sub{i}').mkdir()
    os.link(src / 'f300000', src / 'd/e/again'); os.link(src / 'f300000', src / 'a-first')
    for n in (1, 59, 60, 61, 1000): os.symlink('t' * n, src / f'link{n}')
    os.symlink('t', src / 'd/linked'); os.link(src / 'd/linked', src / 'd/linked2', follow_symlinks=False)
    os.mkfifo(src / 'fifo', 0o640); s_ = socket.socket(socket.AF_UNIX); s_.bind(str(src / 'sock'))
    os.utime(src / 'f1', ns=(1, 1)); os.utime(src / 'f1023', ns=(4 * 10**18, 5 * 10**18 + 123456789)); os.chmod(src / 'f1024', 0o6751)
    os.utime(src / 'd/e', ns=(-5 * 10**17, -5 * 10**17 + 7))
    def attr(name, key, value):
        try: os.setxattr(src / name, key, value, follow_symlinks=False)
        except OSError: pass
    for name in ('f1', 'd', 'many'):
        for key, value in (('user.small', b'v'), ('user.empty', b''), ('user.longer.name', b'w' * 55), ('user.big', b'z' * 500)): attr(name, key, value)
    attr('f1025', 'user.\xe3\x81\x82', b'\xff' * 7)
    root = os.geteuid() == 0
    if root:
        for major, minor in ((1, 3), (8, 300), (300, 1048000)): os.mknod(src / f'dev{major}', 0o620 | stat.S_IFBLK, os.makedev(major, minor))
        os.mknod(src / 'chr', 0o666 | stat.S_IFCHR, os.makedev(5, 1))
        os.lchown(src / 'f1', 70000, 80000); os.lchown(src / 'link59', 3, 4); os.lchown(src / 'd', 1000, 100)
        attr('link1', 'trusted.t', b'1'); attr('f0', 'security.capability', b'\x01\x00\x00\x02\x00\x20' + b'\0' * 14)
        acl = struct.pack('<I', 2) + b''.join(struct.pack('<HHI', *x) for x in ((1, 6, 0xffffffff), (2, 4, 5), (4, 4, 0xffffffff), (8, 1, 70000), (16, 5, 0xffffffff), (32, 4, 0xffffffff)))
        attr('f4096', 'system.posix_acl_access', acl); attr('d', 'system.posix_acl_default', acl)
    want = describe(src)
    # the time stamps of ext2 are whole seconds from 1901 to 2038
    def seconds(t): return {k: v[:3] + [((v[3] // 10**9 + 2**31) % 2**32 - 2**31) * 10**9] + v[4:] for k, v in t.items()}
    can_mount = root and subprocess.run(['unshare', '-m', 'true'], capture_output=True).returncode == 0 and os.path.exists('/dev/loop-control')
    def filled(name, args, offset=0):
        img = os.path.join(d, name + '.img')
        with open(img, 'wb') as f:
            for _ in range(20): f.write(rubbish)                                # what was there before must not show through
            f.truncate((200 << 20) + offset)
        head = open(img, 'rb').read(offset)
        r = run('mke2fs', ['-q', '-d', str(src), *args, img])
        check(f'-d {name}', r.returncode == 0, r.stderr[-300:])
        check(f'-d {name}: nothing before the offset', open(img, 'rb').read(offset) == head)
        if e2fsck:
            plain = img
            if offset:
                plain = img + '.part'; subprocess.run(['dd', 'if=' + img, 'of=' + plain, 'bs=1M', f'skip={offset >> 20}', 'conv=sparse'], capture_output=True)
            c = subprocess.run([e2fsck, '-fn', plain], capture_output=True, env=env)
            check(f'-d {name} e2fsck', c.returncode == 0, c.stdout[-700:])
        if can_mount:
            # the child mounts it where nobody else sees it, and describes what it finds
            at = os.path.join(d, name + '.mnt'); os.mkdir(at)
            code = subprocess.run(['unshare', '-m', sys.executable, '-c', MOUNTED, img, at, str(offset), str(tmp_dev)], capture_output=True)
            got = pickle.loads(code.stdout) if code.returncode == 0 else {'mount': [code.stderr[-300:]]}
            check(f'-d {name} contents', not same(seconds(want) if 'ext2' in name else want, got), same(seconds(want) if 'ext2' in name else want, got))
        elif shutil.which('debugfs') and not offset:
            at = os.path.join(d, name + '.out'); os.mkdir(at)
            subprocess.run(['debugfs', '-R', f'rdump / {at}', img], capture_output=True, env=env)
            for f in src.rglob('f[0-9]*'): check(f'-d {name} {f.name}', f.read_bytes() == Path(at, f.relative_to(src)).read_bytes())
        os.unlink(img)
    MOUNTED = 'import ctypes, hashlib, os, pickle, subprocess, sys\nimg, top, offset, tmp_dev = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])\n' \
        + 'subprocess.run(["mount", "-o", "loop,ro,offset=" + offset, img, top], check=True)\n' + inspect.getsource(describe) \
        + 'sys.stdout.buffer.write(pickle.dumps(describe(top)))\nsys.stdout.flush()\nsubprocess.run(["umount", top])\n'
    rubbish = os.urandom(1 << 20)
    with ThreadPoolExecutor(4) as pool:
        for job in [pool.submit(filled, *x) for x in (('ext4', ['-t', 'ext4']), ('ext4-4k', ['-t', 'ext4', '-b', '4096', '-N', '5000']), ('ext4-plain', ['-t', 'ext4', '-b', '2048', '-O', '^metadata_csum,^64bit,^flex_bg']),
                ('ext4-no-journal', ['-t', 'ext4', '-O', '^has_journal', '-I', '1024']), ('ext2', []), ('ext2-4k', ['-b', '4096', '-N', '6000']), ('ext4-offset', ['-t', 'ext4', '-E', 'offset=3145728'], 3 << 20))]: job.result()
    # refused before anything is written
    img = os.path.join(d, 'small.img')
    def refused(name, size, args, text):
        Path(img).write_bytes(b'x' * size)
        r = run('mke2fs', ['-q', '-t', 'ext4', *args, img])
        check(f'-d {name} refused', r.returncode == 1 and text in r.stderr and open(img, 'rb').read() == b'x' * size, r.stderr)
    refused('too small', 8 << 20, ['-N', '4000', '-d', str(src)], b'no space left')
    refused('too few inodes', 64 << 20, ['-N', '100', '-d', str(src)], b'inodes are too few')
    refused('not there', 8 << 20, ['-d', str(src / 'nope')], b'not a directory')
    refused('a file', 8 << 20, ['-d', str(src / 'f1')], b'not a directory')
    refused('bad offset', 8 << 20, ['-E', 'offset=x'], b'invalid offset')
    inside = src / 'd/own.img'; inside.write_bytes(b'x' * (1 << 20))
    r = run('mke2fs', ['-q', '-d', str(src), str(inside)])
    check('-d with the image inside refused', r.returncode == 1 and inside.read_bytes() == b'x' * (1 << 20), r.stderr)
if fails:
    for f in fails: print('FAIL', f)
    sys.exit(1)
print(f'{n} mkfs checks passed')
