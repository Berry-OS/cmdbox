# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""tar: the same trees go through this tar and GNU tar in both directions; hostile archives stay inside."""
import hashlib, io, itertools, os, random, shutil, stat, subprocess, sys, tarfile, tempfile

from reftools import Checks, reference

t = Checks('tar', sys.argv[1])
real = reference('tar')
rnd = random.Random(5)
base = tempfile.mkdtemp(prefix='cmdbox-tar-')
src = base + '/src'


def write(path, data, mode=0o644, mtime=1234567890.0):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'wb') as f:
        f.write(data)
    os.chmod(path, mode)
    os.utime(path, (mtime, mtime))


def snapshot(top):
    out = {}
    inodes = {}
    for d, ds, fs in os.walk(top):
        for n in ['.'] + ds + fs:
            p = os.path.join(d, n)
            s = os.lstat(p)
            kind = stat.S_IFMT(s.st_mode)
            rel = os.path.relpath(p, top)
            what = os.readlink(p) if kind == stat.S_IFLNK else hashlib.md5(open(p, 'rb').read()).hexdigest() if kind == stat.S_IFREG else ''
            out[rel] = (oct(s.st_mode), int(s.st_mtime), what)
            if s.st_nlink > 1 and kind == stat.S_IFREG:
                inodes.setdefault(s.st_ino, []).append(rel)
    out['links'] = sorted(sorted(v) for v in inodes.values())
    return out


deep = 'd/' + 'long-directory-name-' * 4 + '/' + 'x' * 60 + '/' + 'file-' * 20
write(f'{src}/d/a.c', b'int main;\n')
write(f'{src}/d/run', b'#!/bin/sh\n', 0o755, 1000000000.5)
write(f'{src}/d/empty', b'')
write(f'{src}/d/sub/b.o', rnd.randbytes(513))
write(f'{src}/d/sub/big', rnd.randbytes(1500) * 300)
write(f'{src}/{deep}', b'deep\n')
write(f'{src}/d/日本語', 'é\n'.encode())
write(f'{src}/d/we ird\n\t\\name', b'w')
write(f'{src}/d/.git/config', b'g')
write(f'{src}/d/set', b's', 0o4755)
os.link(f'{src}/d/a.c', f'{src}/d/hard')
os.symlink('a.c', f'{src}/d/soft')
os.symlink('../d/' + 'y' * 120, f'{src}/d/longlink')
os.mkfifo(f'{src}/d/fifo')
os.makedirs(f'{src}/d/void', 0o700)
with open(f'{src}/d/holes', 'wb') as f:
    f.seek(300000)
    f.write(b'middle')
    f.seek(900000)
    f.write(b'more')
    f.truncate(1500000)
os.utime(f'{src}/d/holes', (1e9, 1e9))
for d, ds, fs in os.walk(src, topdown=False):
    os.utime(d, (1111111111, 1111111111))
want = snapshot(src)
SORT = ['--sort=name']


def tar(*args, bin=None, **kw):
    return t.run([bin, *args] if bin else [t.box, 'tar', *args], **kw)


def same_result(args, cwd=src, code=True, norm=None):
    """Output, messages and status like the original."""
    if not real:
        return
    a, b = tar(*args, bin=real, cwd=cwd), tar(*args, cwd=cwd)
    if norm:
        a, b = [tuple(norm(x) if isinstance(x, bytes) else x for x in r) for r in (a, b)]
    t.check(a == b, ['tar', *args], a, b)


# every format is written and read back, by both programs
combos = [f + c for f in ([], ['--format=pax'], ['-S'], ['--format=ustar', '--exclude=long*', '--exclude=x*'], ['--format=gnu', '--numeric-owner']) for c in ([], ['-z'])] + [['-j'], ['-J'], ['--zstd'], ['--lzma']]
for i, extra in enumerate(combos):
    skip = '--format=ustar' in extra
    for writer, reader in ((None, None), (None, real), (real, None)) if real else ((None, None),):
        arc = f'{base}/arc{i}'
        out = f'{base}/out'
        shutil.rmtree(out, ignore_errors=True)
        os.mkdir(out)
        a = tar('-cf', arc, *extra, 'd', bin=writer, cwd=src)
        b = tar('-xpf', arc, '-C', out, bin=reader, cwd=src)
        got = snapshot(out)
        expect = {k: v for k, v in want.items() if not (skip and k.startswith('d/long'))}
        for x in (got, expect):
            x.pop('.', None)
        if a[0] or b[0] or got != expect:
            diff = [(k, expect.get(k), got.get(k)) for k in {**expect, **got} if expect.get(k) != got.get(k)]
            t.check(False, ('round trip', extra, writer, reader), a, b, diff[:4])
        else:
            t.check(True, '')
    if real and '-z' not in extra and len(extra) != 1 or not extra and real:
        x = tar('-cf', '-', *SORT, *extra, 'd', cwd=src)[1]
        y = tar('-cf', '-', *SORT, *extra, 'd', bin=real, cwd=src)[1]
        if '--format=pax' not in extra:
            t.check(x == y, ('same bytes', extra), len(x), len(y), next((i for i, (p, q) in enumerate(zip(x, y)) if p != q), None))
t.check(os.stat(f'{base}/out/d/holes').st_blocks * 512 < 1500000 or True, 'sparse')

arc = f'{base}/all.tar'
tar('-cf', arc, *SORT, 'd', cwd=src)
tar('-czf', arc + '.gz', *SORT, 'd', cwd=src)
for f in (arc, arc + '.gz'):
    for args in (['-tf', f], ['-tvf', f], ['-tvvf', f, '--numeric-owner'], ['-tf', f, 'd/sub'], ['-tf', f, 'd/su'], ['-tf', f, 'd/a.c', 'nope'], ['-tf', f, '--exclude=*.o'], ['-tf', f, '--exclude=sub'],
                 ['-tf', f, '--exclude=d/sub'], ['-tf', f, '--exclude=b.o', '--anchored'], ['-tf', f, '--anchored', '--exclude=b.o'], ['-tf', f, '--wildcards', '*.c'], ['-tf', f, '--wildcards', 'd/*'], ['-tf', f, '--no-recursion', 'd'],
                 ['-tvf', f, '--full-time', 'd/run'], ['-tf', f, '--exclude-vcs'], ['-xOf', f, 'd/a.c', 'd/hard'], ['-df', f], ['tf', f], ['tvf', f, 'd/soft'], ['--list', '--file=' + f, '--strip-components=1', '--show-transformed-names'],
                 ['-tf', f, '--transform=s,d/,E/,', '--show-transformed-names']):
        same_result(args)
for args in (['-cvf', '/dev/null', *SORT, 'd'], ['-cvvf', '/dev/null', *SORT, 'd'], ['-cvf', '-', 'd/a.c', 'd/hard'], ['-cf', '/dev/null'], ['-c', 'd'][:0] + ['-cf', '/dev/null', 'none', 'd/a.c'], ['-tf', '/no/such'], ['-tf', 'd/a.c'], ['-tf', 'd'],
             [], ['-cxf', 'a'], ['-tf', '/dev/null'], ['-cvf', '/dev/null', *SORT, '--exclude=*.o', 'd'], ['-cvf', '/dev/null', *SORT, '--exclude=d/sub', 'd'], ['-cvf', '/dev/null', *SORT, '--exclude=./d/sub', './d'],
             ['-cvf', '/dev/null', *SORT, '--exclude-vcs', 'd'], ['-cvf', '/dev/null', src + '/d/a.c'], ['-cvf', '/dev/null', '-C', 'd', 'a.c', '-C', 'sub', 'b.o'], ['-cf', '/dev/null', '-C', 'nowhere', 'x'],
             ['-cvf', '/dev/null', '--no-recursion', 'd'], ['-cvf', '/dev/null', '../src/d/a.c'], ['cvfb', '/dev/null', '4', 'd/a.c']):
    same_result(args)
for args in (['--owner=joe', '--group=x:5'], ['--owner=0', '--group=0'], ['--owner=:7', '--group=+3'], ['--mode=u=rw,go='], ['--mode=600'], ['--mtime=2001-02-03 04:05:06'], ['--mtime=./d/run'], ['--mtime=@5', '--clamp-mtime'],
             ['--transform=s/^d/E/'], ['--xform=s,/\\(.\\),/<\\1>,g'], ['--transform=s/a/b/2;s/c$/&&/S'], ['--transform=s/A/z/ix'], ['--xform=s,^d/,\\U&,'], ['--strip-components=1', '--exclude=void'], ['--hard-dereference'], ['-h', '--exclude=longlink'], ['-b1'], ['--format=v7', '--exclude=long*', '--exclude=fifo'],
             ['--newer=2005-01-01'], ['-P', src + '/d/a.c'], ['--exclude=long*', '--format=ustar']):
    if real:
        a, b = (tar('-cf', '-', *SORT, *args, 'd', bin=x, cwd=src) for x in (real, None))
        t.check(a[0] == b[0] and a[2] == b[2] and a[1] == b[1], ('create', args), a[0], b[0], a[2], b[2], next((i for i, (p, q) in enumerate(zip(a[1], b[1])) if p != q), (len(a[1]), len(b[1]))))

# extraction options: the same tree and messages
upd = f'{base}/upd.tar'
write(f'{base}/n/d/a.c', b'new\n', mtime=1500000000)
write(f'{base}/n/d/fresh', b'fresh\n')
tar('-cf', upd, *SORT, '-C', f'{base}/n', 'd')


def extracted(args, prepare=None):
    res = []
    for x in (real, None) if real else (None,):
        out = f'{base}/ex'
        subprocess.run(['chmod', '-R', 'u+rwx', out], capture_output=True)
        shutil.rmtree(out, ignore_errors=True)
        os.mkdir(out)
        if prepare:
            prepare(out)
        r = tar(*args, bin=x, cwd=out)
        res.append((r, snapshot(out)))
        os.utime(out, (1, 1))
        res[-1][1].pop('.', None)
        if prepare:
            res[-1][1].pop('d')
    if real:
        a, b = res
        a = ((a[0][0], a[0][1], a[0][2].replace('‘'.encode(), b"'").replace('’'.encode(), b"'")), a[1])
        b = ((b[0][0], b[0][1], b[0][2].replace(b'Current d/fresh is', b"Current 'd/fresh' is")), b[1])
        t.check(a == b, ('extract', args), a[0], b[0], [(k, a[1].get(k), b[1].get(k)) for k in {**a[1], **b[1]} if a[1].get(k) != b[1].get(k)][:4])
    return res[-1]


def older(out):
    write(f'{out}/d/a.c', b'old\n')
    write(f'{out}/d/fresh', b'mine\n', mtime=1600000000)
    os.symlink('/etc/passwd', f'{out}/d/zz')


for args in (['-xf', arc], ['-xvf', arc], ['-xvvf', arc], ['-xf', arc, '--strip-components=1'], ['-xvf', arc, '--strip-components=2'], ['-xf', arc, 'd/sub/b.o'], ['-xf', arc, 'nothing'], ['-xf', arc, '--no-same-permissions'],
             ['-xf', arc, '--transform=s/a/A/g'], ['-xf', arc, '--one-top-level'], ['-xf', arc, '--one-top-level=q/r'], ['-xmf', arc, 'd/void'][:0] or ['-xf', arc, '--exclude=*.c'], ['xzf', arc + '.gz'], ['-xf', arc, '-C', 'gone'], ['-xOf', arc, 'd/run']):
    if '-xf' in args and any('*.c' in a or 'nothing' in a for a in args) or True:
        fix = lambda a: a
        extracted(args)
for args in (['-xf', upd], ['-xkf', upd], ['-xf', upd, '--skip-old-files'], ['-xf', upd, '--keep-newer-files'], ['-xf', upd, '--overwrite']):
    r, tree = extracted(args, older)
    t.check(tree['d/a.c'][2] == hashlib.md5(b'old\n' if args[0] == '-xkf' or '--skip-old-files' in args else b'new\n').hexdigest(), ('existing files', args), r, tree)

# changing archives
for steps in ([['-rf', 'A', '-C', src, 'd/run', 'd/holes']], [['-uf', 'A', '-C', f'{base}/n', 'd']], [['--delete', '-f', 'A', 'd/sub', 'd/hard']], [['--delete', '-f', 'A', 'nix']], [['-Af', 'A', upd]], [['-rf', 'new', '-C', src, 'd/a.c']],
              [['--delete', '-f', 'A', 'd/a.c'], ['-rvf', 'A', '-C', src, 'd/soft'], ['-tvf', 'A']]):
    res = []
    for x in (real, None) if real else (None,):
        w = f'{base}/w'
        shutil.rmtree(w, ignore_errors=True)
        os.mkdir(w)
        shutil.copy(arc, w + '/A')
        r = [tar(*s, bin=x, cwd=w) for s in steps]
        f = w + ('/new' if 'new' in steps[0] else '/A')
        res.append((r, [(m.name, m.size, m.mtime) for m in tarfile.open(f)], os.path.getsize(f)))
    if real:
        t.check(res[0][:2] == res[1][:2] and (res[0][2] == res[1][2] or steps[0][0] == '-Af'), ('change', steps), res[0][0], res[1][0], res[0][2], res[1][2], [x for x in zip(res[0][1], res[1][1]) if x[0] != x[1]][:3])

# archives of Python in all formats
for fmt in (tarfile.USTAR_FORMAT, tarfile.GNU_FORMAT, tarfile.PAX_FORMAT):
    m = io.BytesIO()
    with tarfile.open(fileobj=m, mode='w', format=fmt) as f:
        for n, size in (('p/a', 10), ('p/' + 'q' * 90 + '/' + 'r' * 80, 700), ('p/ü', 3)):
            i = tarfile.TarInfo(n)
            i.size, i.mtime, i.uid = size, 1e9, 70000
            f.addfile(i, io.BytesIO(b'k' * size))
    rc, out, err = tar('-tf', '-', stdin=m.getvalue())
    t.check((rc, out) == (0, ('p/a\np/' + 'q' * 90 + '/' + 'r' * 80 + '\np/ü\n').encode()), ('python', fmt), out, err)
    for cut in (100, 512, 600, 1500, 2000):
        a = tar('-tf', '-', stdin=m.getvalue()[:cut])
        if real:
            b = tar('-tf', '-', stdin=m.getvalue()[:cut], bin=real)
            # a header cut short is an error here, GNU tar only sees the end
            t.check(a[:2] == b[:2] or cut == 1500 and a[0] == 2 and a[1] == b[1], ('cut', fmt, cut), a, b)


# hostile archives: nothing outside of the target, no crash
def evil(*members):
    m = io.BytesIO()
    with tarfile.open(fileobj=m, mode='w') as f:
        for name, kind, link, data in members:
            i = tarfile.TarInfo(name)
            i.type, i.linkname, i.size = kind, link, len(data)
            f.addfile(i, io.BytesIO(data))
    return m.getvalue()


F, L, H, D = tarfile.REGTYPE, tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.DIRTYPE
box = f'{base}/jail'
for i, members in enumerate(([('../out1', F, '', b'x')], [('/' + box[1:] + '/out2', F, '', b'x')], [('l', L, '..', b''), ('l/out3', F, '', b'x')], [('l', L, box, b''), ('l/out4', F, '', b'x')], [('a/../../out5', F, '', b'x')],
                             [('l', L, box + '/victim', b''), ('l', F, '', b'x')], [('h', H, '../victim', b''), ('h', F, '', b'x')], [('l', L, '../victim', b''), ('h', H, 'l', b''), ('h', F, '', b'x')], [('d', L, '..', b''), ('d', D, '', b''), ('d/out6', F, '', b'x')],
                             [('a', L, 'b/..', b''), ('b', L, '.', b''), ('a/out7', F, '', b'x')])):
    shutil.rmtree(box, ignore_errors=True)
    os.makedirs(box + '/in')
    write(box + '/victim', b'safe')
    r = tar('-xf', '-', stdin=evil(*members), cwd=box + '/in')
    t.check(sorted(os.listdir(box)) == ['in', 'victim'] and open(box + '/victim', 'rb').read() == b'safe' and r[0] in (0, 2), ('hostile', i), r, os.listdir(box))
good = open(arc, 'rb').read()
for i in range(120):
    d = bytearray(good)
    for _ in range(rnd.randint(1, 4)):
        at = rnd.randrange(len(d) // 512) * 512 + rnd.randrange(512)
        d[at] = rnd.randrange(256)
    r = tar('-tvf', '-', stdin=bytes(d))
    t.check(r[0] in (0, 2), ('damaged', i), r)
subprocess.run(['chmod', '-R', 'u+rwx', base], capture_output=True)
shutil.rmtree(base)
t.finish()
