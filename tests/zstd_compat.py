# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""zstd: round trips, damaged input, and both directions with the original zstd."""
import os, random, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

from reftools import Checks, reference

t = Checks('zstd', sys.argv[1])
rnd = random.Random(11)
real = reference('zstd')
words = [bytes(rnd.choice(b'abcdefghijklmnop') for _ in range(rnd.randint(2, 9))) for _ in range(800)]


def text(n):
    out = b' '.join(rnd.choice(words) for _ in range(n // 6 + 1))
    return out[:n]


samples = {'empty': b'', 'one': b'x', 'run': b'z' * 300000, 'random': rnd.randbytes(200000), 'text': text(400000), 'far': rnd.randbytes(150000) * 3,
           'binary': open(t.box, 'rb').read(1500000), 'two': b'ab' * 70000, 'bytes': bytes(range(256)) * 9, 'skew': bytes(min(255, int(rnd.expovariate(0.2))) for _ in range(140000)),
           'mixed': text(130000) + rnd.randbytes(140000) + b'\0' * 200000 + text(70000)}
for i in range(60):
    n = int(2 ** rnd.uniform(0, 17))
    k = rnd.choice([1, 2, 3, 10, 40, 256])
    samples[f'r{i}'] = bytes(rnd.randrange(k) for _ in range(n)) if i % 2 else text(n)


def round_trip(job):
    name, level = job
    data = samples[name]
    bad = []
    rc, packed, err = t.applet('zstd', '-c', *level, stdin=data)
    if rc != 0:
        return [(job, 'compress', rc, err)]
    rc, back, err = t.applet('zstd', '-dc', stdin=packed)
    if rc or back != data:
        bad.append((job, 'own', rc, err))
    if real:
        rc, back, err = t.run([real, '-dc'], stdin=packed)
        if rc or back != data:
            bad.append((job, 'original reads ours', rc, err))
        rc, theirs, _ = t.run([real, '-c', *[a for a in level if not a.startswith('--no')]], stdin=data)
        rc, back, err = t.applet('zstd', '-dc', stdin=theirs)
        if rc or back != data:
            bad.append((job, 'ours reads the original', rc, err))
        if len(data) > 100000 and len(packed) > len(theirs) * 1.12 + 64:
            bad.append((job, 'size', len(packed), len(theirs)))
    return bad


jobs = [(n, l) for n in samples for l in (['-1'], ['-3'], ['-9'], ['-19'], ['-3', '--no-check'])]
with ThreadPoolExecutor(8) as pool:
    for job, bad in zip(jobs, pool.map(round_trip, jobs)):
        t.check(not bad, job, *bad)

# damaged input must be refused, never crash
packed = t.applet('zstd', '-c', stdin=samples['text'][:60000])[1]


def damaged(i):
    r = random.Random(i)
    d = bytearray(packed)
    if i % 4 == 0:
        d = d[:r.randrange(1, len(d))]
    else:
        for _ in range(r.randint(1, 3)):
            d[r.randrange(4, len(d))] ^= 1 << r.randrange(8)
    rc, out, err = t.applet('zstd', '-dc', stdin=bytes(d))
    return rc == 1 or out == samples['text'][:60000], rc, err


with ThreadPoolExecutor(8) as pool:
    for i, (ok, rc, err) in enumerate(pool.map(damaged, range(400))):
        t.check(ok, ('damaged', i), rc, err)

with tempfile.TemporaryDirectory() as d:
    def put(name, data):
        with open(f'{d}/{name}', 'wb') as f:
            f.write(data)
        return name
    def get(name):
        try:
            return open(f'{d}/{name}', 'rb').read()
        except OSError:
            return None
    put('a', samples['text'])
    os.chmod(d + '/a', 0o640)
    os.utime(d + '/a', (1e9, 1e9))
    t.check(t.applet('zstd', '-q', 'a', cwd=d)[0] == 0 and get('a') and get('a.zst'), 'zstd FILE keeps the original')
    st = os.stat(d + '/a.zst')
    t.check(st.st_mode & 0o777 == 0o640 and st.st_mtime == 1e9, 'mode and time', oct(st.st_mode), st.st_mtime)
    t.check(t.applet('zstd', '-q', 'a', cwd=d)[0] == 1, 'does not overwrite')
    t.check(t.applet('zstd', '-qf', '--rm', 'a', cwd=d)[0] == 0 and get('a') is None, '--rm')
    t.check(t.applet('zstd', '-t', '-q', 'a.zst', cwd=d)[0] == 0, '-t')
    t.check(b'XXH64' in t.applet('zstd', '-l', 'a.zst', cwd=d)[1], '-l')
    t.check(t.applet('unzstd', '-q', 'a.zst', cwd=d)[0] == 0 and get('a') == samples['text'], 'unzstd')
    t.check(t.applet('zstd', '-qd', 'a.zst', '-o', 'b', cwd=d)[0] == 0 and get('b') == samples['text'], '-o')
    t.check(t.applet('zstdcat', 'a.zst', 'a', cwd=d)[1] == samples['text'] * 2, 'zstdcat passes plain files on')
    t.check(t.applet('zstd', '-q', 'none', cwd=d)[0] == 1, 'missing file')
    put('junk', b'not compressed')
    t.check(t.applet('zstd', '-dc', 'junk', cwd=d)[0] == 1, 'not zstd')
    t.check(t.applet('zstd', '-dc', stdin=packed + b'\x50\x2a\x4d\x18\x03\0\0\0abc' + packed)[1] == samples['text'][:60000] * 2, 'several frames and a skippable one')
    put('big', b''.join(text(3000) + b'%d' % i for i in range(1500)) + samples['random'] * 12)
    for args in (['-1'], ['-6'], ['--long=24', '-3']):
        t.check(t.applet('zstd', '-qf', *args, 'big', cwd=d)[0] == 0 and t.applet('zstd', '-dc', 'big.zst', cwd=d)[1] == get('big'), ('large', args))
        if real:
            t.check(t.run([real, '-dc', 'big.zst'], cwd=d)[1] == get('big'), ('large, original', args))

    # dictionaries: a trained one (made by the original), and any other file
    parts = [bytes(text(300)) for _ in range(400)]
    for i, p in enumerate(parts):
        put(f's{i}', p)
    put('raw', b''.join(parts[:40]))
    dicts = ['raw']
    if real and t.run([real, '-q', '--train', *[f's{i}' for i in range(300)], '-o', 'trained', '--maxdict=20000'], cwd=d)[0] == 0:
        dicts.append('trained')

    def with_dict(job):
        dic, level, name = job
        want = get(name)
        a = t.applet('zstd', '-q', f'-{level}', '-D', dic, '-c', name, cwd=d)[1]
        ok = t.applet('zstd', '-dc', '-D', dic, stdin=a, cwd=d)[1] == want
        if real:
            b = t.run([real, '-q', f'-{level}', '-D', dic, '-c', name], cwd=d)[1]
            ok = ok and t.run([real, '-q', '-dc', '-D', dic], stdin=a, cwd=d)[1] == want and t.applet('zstd', '-dc', '-D', dic, stdin=b, cwd=d)[1] == want
        plain = t.applet('zstd', '-q', f'-{level}', '-c', name, cwd=d)[1]
        return ok and (name == 'big' or len(a) < len(plain))
    todo = [(x, l, f's{300 + i}') for x in dicts for i, l in enumerate((1, 3, 6, 9, 13, 19) * 8)] + [(x, l, 'big') for x in dicts for l in (1, 6)]
    with ThreadPoolExecutor(8) as pool:
        for job, ok in zip(todo, pool.map(with_dict, todo)):
            t.check(ok, ('dictionary', job))
    if 'trained' in dicts:
        t.applet('zstd', '-qf', '-D', 'trained', 's1', cwd=d)
        t.check(t.applet('zstd', '-dc', 's1.zst', cwd=d)[0] == 1, 'needs its dictionary')
    put('old', samples['text'])
    put('new', samples['text'][:5000] + b'something new' + samples['text'][5000:])
    delta = t.applet('zstd', '-q', '--patch-from=old', '-c', 'new', cwd=d)[1]
    t.check(len(delta) < 200 and t.applet('zstd', '-dc', '--patch-from=old', stdin=delta, cwd=d)[1] == get('new'), '--patch-from', len(delta))
t.finish()
