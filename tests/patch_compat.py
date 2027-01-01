# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""patch: messages, results, rejects and backups like GNU patch, on random edits and on fixed cases."""
import os, random, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

from reftools import Checks, reference

t = Checks('patch', sys.argv[1])
real = reference('patch')
diff = shutil.which('diff')
base = tempfile.mkdtemp(prefix='cmdbox-patch-')


def tree(top):
    out = {}
    for d, ds, fs in os.walk(top):
        for n in fs + [x for x in ds if os.path.islink(os.path.join(d, x))]:
            p = os.path.join(d, n)
            out[os.path.relpath(p, top)] = os.readlink(p) if os.path.islink(p) else (oct(os.stat(p).st_mode), open(p, 'rb').read())
        out[os.path.relpath(d, top) + '/'] = ''
    return out


def go(exe, files, patch, args, where):
    shutil.rmtree(where, ignore_errors=True)
    os.makedirs(where)
    for n, data in files.items():
        p = os.path.join(where, n)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        if isinstance(data, str):
            os.symlink(data, p)
        else:
            with open(p, 'wb') as f:
                f.write(data)
    env = {'PATH': os.environ['PATH'], 'LC_ALL': 'C.UTF-8', 'TZ': 'UTC'}
    argv = ['patch', *args] if exe else [t.box, 'patch', *args]
    # a session of its own: no terminal to ask on
    p = subprocess.run(argv, executable=exe, input=patch, capture_output=True, cwd=where, env=env, start_new_session=True, timeout=20)
    res = tree(where)
    shutil.rmtree(where)
    return p.returncode, p.stdout, p.stderr, res


count = 0


def compare(job):
    i, files, patch, args = job
    b = go(None, files, patch, args, f'{base}/b{i}')
    a = go(real, files, patch, args, f'{base}/a{i}') if real else (*b[:3], dict(b[3]))
    return a, b


jobs = []


def case(files, patch, *args):
    jobs.append((len(jobs), files, patch if isinstance(patch, bytes) else patch.encode(), list(args)))


def udiff(a, b, *opts):
    with tempfile.TemporaryDirectory() as d:
        for n, data in (('a', a), ('b', b)):
            with open(f'{d}/{n}', 'wb') as f:
                f.write(data)
        return subprocess.run([diff, *opts, '--label', 'f', '--label', 'f', 'a', 'b'], cwd=d, capture_output=True).stdout


def edits(r, lines, n):
    lines = list(lines)
    for _ in range(n):
        i = r.randrange(len(lines) + 1)
        k = r.random()
        if k < .4:
            lines[i:i] = [b'new %d\n' % r.randrange(100) for _ in range(r.randint(1, 3))]
        elif k < .7:
            del lines[i:i + r.randint(1, 3)]
        elif i < len(lines):
            lines[i] = b'changed %d\n' % r.randrange(100)
    return lines


if real and diff:
    for seed in range(260):
        r = random.Random(seed)
        words = r.choice([4, 30, 1000])
        a = [b'line %d\n' % r.randrange(words) for _ in range(r.randint(0, 60))]
        b = edits(r, a, r.randint(1, 6))
        mine = edits(r, a, r.randint(0, 3)) if seed % 3 else a
        join = [b''.join(x) for x in (a, b, mine)]
        if seed % 7 == 0:
            join = [x.rstrip(b'\n') if r.random() < .6 else x for x in join]
        form = r.choice([['-u'], ['-u'], ['-c'], [], ['-U1'], ['-U0'], ['-C1']])
        p = udiff(join[0], join[1], *form)
        if not p:
            continue
        args = r.choice([[], [], ['-R'], ['-N'], ['-f'], ['-t'], ['-F0'], ['-F3'], ['-l'], ['-b'], ['--dry-run'], ['-s'], ['--reject-format=context'], ['--reject-format=unified'], ['-r', 'rj'], ['-o', 'out'], ['--no-backup-if-mismatch'], ['-E']])
        target = join[1] if '-R' in args and seed % 2 else join[2]
        case({'f': target}, p, *args, *(['f'] if not form or seed % 2 else ['-p0']))

old = b''.join(b'%d\n' % i for i in range(1, 31))
new = old.replace(b'\n5\n', b'\nfive\n').replace(b'\n20\n', b'\ntwenty\n')
U = b'--- x/f\t2001-01-01 00:00:00 +0000\n+++ y/f\t2001-01-02 00:00:00 +0000\n@@ -2,7 +2,7 @@ func\n 2\n 3\n 4\n-5\n+five\n 6\n 7\n 8\n@@ -17,7 +17,7 @@\n 17\n 18\n 19\n-20\n+twenty\n 21\n 22\n 23\n'
add = b'--- /dev/null\t1970-01-01 00:00:00 +0000\n+++ b/d/new\t2001-01-02 00:00:00 +0000\n@@ -0,0 +1,2 @@\n+one\n+two\n'
rm = b'--- a/d/new\t2001-01-02 00:00:00 +0000\n+++ /dev/null\t1970-01-01 00:00:00 +0000\n@@ -1,2 +0,0 @@\n-one\n-two\n'
epoch = add.replace(b'/dev/null', b'a/d/new')
F = {'f': old}
for args in ([], ['-p1'], ['-p0'], ['-p2'], ['f'], ['-R'], ['-p1', '-b'], ['-p1', '-b', '-z', '.bak'], ['-p1', '-b', '-B', 'old/'], ['-p1', '-b', '-Y', 'x.'], ['-p1', '-V', 'numbered'], ['-p1', '-V', 'simple'], ['-p1', '-o', '-'], ['-T'], ['-p1', '-Z'],
             ['-s'], ['--dry-run'], ['-d', '.', '-p1'], ['-f', '-R'], ['-t', '-R'], ['-N', '-R'], ['nothere']):
    case(F, U, *args)
case(F, b'some text\nIndex: f\n\n' + U)
case(F, b'Index: f\n' + U.replace(b'x/f', b'x/g').replace(b'y/f', b'y/g'))
case(F, b'Index: f\n' + U.split(b'\n', 2)[2])
case(F, b'From: a\n\n' + U + b'-- \n2.1\n')
case(F, U.replace(b'\n', b'\r\n'))
case(F, U.replace(b'\n', b'\r\n'), '--binary')
case({'f': new}, U)
case({'f': new}, U, '-N')
case({'f': new}, U, '-t')
case({'f': new}, U, '-f')
case({'f': old.replace(b'\n4\n', b'\n4  \n')}, U, '-l')
case({'f': old.replace(b'\n4\n', b'\n4  \n').replace(b'\n19\n', b'\nxx\n')}, U)
case({'f': old.replace(b'\n4\n', b'\n').replace(b'\n19\n', b'\nxx\n')}, U, '-F1')
for p in (add, rm, epoch):
    for files in ({}, {'d/new': b'one\ntwo\n'}, {'d/new': b'one\nxx\n'}, {'d/new': b''}, {'d/new': b'one\ntwo\nthree\n'}, {'d/new': b'one\ntwo\n', 'd/z': b''}):
        for args in (['-p1'], ['-p1', '-N'], ['-p1', '-R'], ['-p1', '-t'], ['-p1', '-f'], ['-p1', '-E']):
            if (p, files, args[1:]) != (rm, {}, ['-f']):
                case(files, p, *args)
case({}, b'garbage\n')
case({}, b'')
case(F, U[:-20])
case(F, U.replace(b'\n 3\n', b'\n?3\n'))
case(F, U, '-p1', 'f', 'nofile')
case(F, U, '-p1', '-i', 'nofile')
case(F, U + U.replace(b'x/f', b'x/g').replace(b'y/f', b'y/g'), '-p1')
case(dict(F, g=old), U + U.replace(b'x/f', b'x/g').replace(b'y/f', b'y/g'), '-p1')
case(F, U.replace(b'x/f', b'../f').replace(b'y/f', b'../f'), '-p0')
case(F, U.replace(b'x/f', b'/etc/f').replace(b'y/f', b'/etc/f'), '-p0')
for a, b in ((b'../a', b'../b'), (b'../a', b'f'), (b'f', b'../b'), (b'nofile', b'/c'), (b'nofile', b'nofile')):
    for args in (['-p0'], ['-p0', '-s'], ['-p0', '-f', '-R']):
        case(F, U.replace(b'x/f', a).replace(b'y/f', b), *args)
case({'x/f': old, 'l': 'x'}, U.replace(b'x/f', b'l/f').replace(b'y/f', b'l/f'), '-p0')
case({'f': 'g', 'g': old}, U, '-p1')
case({'f': 'g', 'g': old}, U, '-p1', '--follow-symlinks')
G = b'diff --git a/f b/f\nold mode 100644\nnew mode 100755\nindex 1..2\n--- a/f\n+++ b/f\n@@ -2,7 +2,7 @@\n 2\n 3\n 4\n-5\n+five\n 6\n 7\n 8\ndiff --git a/e b/e\nnew file mode 100644\nindex 0..1\ndiff --git a/r b/s/r2\nsimilarity index 100%\nrename from r\nrename to s/r2\ndiff --git a/gone b/gone\ndeleted file mode 100644\nindex 1..0\n--- a/gone\n+++ /dev/null\n@@ -1 +0,0 @@\n-k\n'
G2 = b'diff --git a/r b/r2\nsimilarity index 80%\nrename from r\nrename to r2\nindex 1..2 100644\n--- a/r\n+++ b/r2\n@@ -1 +1,2 @@\n r\n+more\ndiff --git a/c b/c2\nsimilarity index 80%\ncopy from c\ncopy to c2\nindex 1..2 100644\n--- a/c\n+++ b/c2\n@@ -1 +1,2 @@\n c\n+more\ndiff --git a/l b/l\nnew file mode 120000\nindex 0..1\n--- /dev/null\n+++ b/l\n@@ -0,0 +1 @@\n+target\n\\ No newline at end of file\n'
gf = {'f': old, 'r': b'r\n', 'gone': b'k\n', 'c': b'c\n'}
for p in (G, G2):
    for args in (['-p1'], ['-p1', '--dry-run'], ['-p1', '-s'], ['-p1', '-b']):
        case(gf, p, *args)
case({}, G2.split(b'diff --git a/l')[0], '-p1')
case({'f': b'x'}, b'diff --git a/f b/f\nindex 1..2 100644\nGIT binary patch\nliteral 1\nIc${NkU}K8G\n\n', '-p1')

# --merge, --ifdef and ed scripts
def lines(s):
    return b''.join(b'%c\n' % c for c in s)


L = lines(b'abcdefghijklmnop')
N = L.replace(b'h\n', b'H\nH2\n')
MP = b'--- f\n+++ f\n@@ -5,7 +5,8 @@\n e\n f\n g\n-h\n+H\n+H2\n i\n j\n k\n'
mine = L.replace(b'h\n', b'Q\n')
for m in ('--merge', '--merge=diff3'):
    for cur in (L, N, mine, b'x\ny\n' + L, L.replace(b'g\n', b'G\n'), L.replace(b'g\nh\n', b'G\nQ\n')):
        case({'f': cur}, MP, m)
case({'f': mine}, MP, '--merge', '--dry-run')
case({'f': mine}, MP, '--merge', '-b')
case({'f': N.replace(b'H2', b'Q')}, MP, '--merge', '-R')
case({'f': L}, MP, '--merge=xx')
for args in (['-DX'], ['--ifdef=X'], ['-D', '1 x'], ['-D', '']):
    case({'f': L}, MP, *args)
case({'f': N}, MP, '-DX', '-R')
case({'f': L}, MP.replace(b'-h\n', b' h\n').replace(b'+5,8', b'+5,9'), '-DX')
case({'f': L}, MP.replace(b'+H\n+H2\n', b'').replace(b'+5,8', b'+5,6'), '-DX')
case({'f': b'1\n2\n'}, MP, '-DX')
if not real or shutil.which('ed'):
    for args in (['f'], ['-e', 'f'], ['f', '-o', 'out'], ['f', '-b'], ['f', '--dry-run'], ['-s', 'f']):
        case({'f': L}, b'11d\n8c\nH\nH2\n.\n2a\n..\n.\ns/.//\n', *args)

with ThreadPoolExecutor(8) as pool:
    for (i, files, patch, args), (a, b) in zip(jobs, pool.map(compare, jobs)):
        # the original leaves out this mark in rejects, writes rejects of normal diffs
        # that nothing can read, and creates the file of -o without the usual mode
        for x in a[3], b[3]:
            for k, v in x.items():
                if k.endswith('.rej') or k == 'rj':
                    normal = not patch.startswith((b'---', b'***', b'diff', b'some', b'From'))
                    x[k] = 'normal' if normal else v[1].replace(b'\n\\ No newline at end of file\n', b'').rstrip(b'\n')
                elif k == 'out':
                    x[k] = v[1]
        t.check(a == b, (i, args), patch[:300] if os.environ.get('SHOW') else '', a[:3], b[:3], {k: (a[3].get(k), b[3].get(k)) for k in {**a[3], **b[3]} if a[3].get(k) != b[3].get(k)})

# without the original: a few fixed results
for args, files, patch, want in ((['-p1'], F, U, {'f': new}), (['-p1', '-R'], {'f': new}, U, {'f': old}), (['-p1'], {}, add, {'d/new': b'one\ntwo\n'}), (['--merge'], {'f': mine}, MP, {'f': mine.replace(b'Q\n', b'<<<<<<<\nQ\n=======\nH\nH2\n>>>>>>>\n')}), (['f'], {'f': L}, b'8c\nH\nH2\n.\n', {'f': N}), (['-DX'], {'f': L}, MP, {'f': L.replace(b'h\n', b'#ifndef X\nh\n#else\nH\nH2\n#endif\n')}), (['-p1'], gf, G2, {'r2': b'r\nmore\n', 'c2': b'c\nmore\n', 'l': 'target'})):
    r = go(None, files, patch, args, f'{base}/x')
    got = {k: (v if isinstance(v, str) else v[1]) for k, v in r[3].items()}
    t.check(r[0] == (args == ['--merge']) and all(got.get(k) == v for k, v in want.items()), ('fixed', args), r)
os.makedirs(base, exist_ok=True)
shutil.rmtree(base)
t.finish()
