# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""Inputs larger than the memory a command may use: the results have to be the same as without a limit."""
import bz2, gzip, hashlib, http.server, lzma, os, random, re, struct, subprocess, sys, tempfile, threading
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import quote

from reftools import Checks

t = Checks('small memory', sys.argv[1])
LIMIT = 40000  # KiB; the texts have 60 MB
r = random.Random(7)
words = [''.join(r.choice('abcdefghij') for _ in range(r.randint(1, 9))) for _ in range(3000)]
base = [' '.join(r.choice(words) for _ in range(6)) for _ in range(20000)]
lines = [f'{r.randrange(10**6)} {base[r.randrange(20000)]}' for _ in range(1450000)]
changed = list(lines)
changed[3] = 'first change'
del changed[700000:700003]
changed.insert(1400000, 'new line')
text, text2 = ('\n'.join(x) + '\n' for x in (lines, changed))
md5 = lambda s: hashlib.md5(s.encode() if isinstance(s, str) else s).hexdigest()
number = lambda l: int(l.split(' ', 1)[0])
runs = sorted(lines)
unique = {}
for l in lines:
    unique.setdefault(number(l), l)
by_number = '\n'.join(sorted(lines, key=number)) + '\n'
hunks = f"""4c4
< {lines[3]}
---
> first change
700001,700003d700000
< {lines[700000]}
< {lines[700001]}
< {lines[700002]}
1400003a1400001
> new line
"""
back = '\n'.join(reversed(lines)) + '\n'
sorted_text = '\n'.join(runs) + '\n'
cells = [l.split() for l in lines]
widths = [max(map(len, x)) for x in zip(*cells)]
table = ''.join('  '.join(x.ljust(w) for x, w in zip(c, widths[:-1] + [0])) + '\n' for c in cells)
json_rows = ',{\n'.join('         "a": "%s",\n         "b": "%s"\n      }' % tuple(l.split(' ', 1)) for l in lines)
json_table = '{\n   "table": [\n      {\n' + json_rows + '\n   ]\n}\n'
wide = max(map(len, lines)) + 3  # three columns filled from top to bottom
down = (len(lines) + 2) // 3
filled = ''.join(''.join(x.ljust(wide) for x in lines[i:len(lines):down][:-1]) + lines[i:len(lines):down][-1] + '\n' for i in range(down))
rows = ''.join(''.join(x.ljust(wide) for x in lines[i:i + 3][:-1]) + lines[i:i + 3][-1] + '\n' for i in range(0, len(lines), 3))
# a hunk that belongs 900000 lines further up
far_old = '\n'.join(lines[300000:300003]) + '\n'
far_new = lines[300000] + '\nnew\n' + lines[300002] + '\n'
far = f'''--- a
+++ a
@@ -1200001,3 +1200001,3 @@
 {lines[300000]}
-{lines[300001]}
+new
 {lines[300002]}
'''
cases = [
    ('sort a', md5(sorted_text)),
    ('cat a | sort', md5(sorted_text)),
    ('sort -S 1M a', md5(sorted_text)),
    ('sort -S 1M --batch-size=3 a', md5(sorted_text)),
    ('sort -r a', md5('\n'.join(reversed(runs)) + '\n')),
    ('sort -s -n a', md5(by_number)),
    ('sort -s -k1,1n a', md5(by_number)),
    ('sort -u -n a', md5('\n'.join(unique[k] for k in sorted(unique)) + '\n')),
    ('cp a $T/a; sort -o $T/a $T/a; cat $T/a', md5(sorted_text)),
    ('sort a > $T/a; sort -m -o $T/a $T/a $T/a; cat $T/a', md5(''.join(f'{l}\n{l}\n' for l in runs))),
    ('sort a | sort -c && echo sorted', md5('sorted\n')),
    # some 50 bytes for each line between the first and the last difference, but not the text
    ('ulimit -v 130000; diff a b', md5(hunks)),
    ('ulimit -v 130000; cat b | diff a -', md5(hunks)),
    ('diff -q a b', md5('Files a and b differ\n')),
    ('strings a', md5(text)),
    ('tac a', md5(back)),
    ('cat a | tac', md5(back)),
    ("tac -s ' ' a", md5(''.join(reversed(re.findall('[^ ]* |[^ ]+$', text))))),
    ('shuf a | sort', md5(sorted_text)),
    ('split -n 3 a $T/s; cat $T/s*', md5(text)),
    ('split -C 5M a $T/s; cat $T/s*', md5(text)),
    ('head -c 20000000 a | xxd | xxd -r', md5(text[:20000000])),
    ('head -c 20000000 a | xxd -p | xxd -r -p', md5(text[:20000000])),
    ('xz -1c a | xz -dc', md5(text)),
    ('lzma -1c a | lzma -dc', md5(text)),
    ('jq -Rr . a', md5(text)),
    ('less a', md5(text)),
    ('echo x | sed "r a"', md5('x\n' + text)),
    ('curl -s file://$PWD/a', md5(text)),
    ('curl -s -T a http://127.0.0.1:$PORT/', md5(f'PUT {len(text)} {md5(text)}\n')),
    ('cat a | curl -s -T - http://127.0.0.1:$PORT/', md5(f'PUT {len(text)} {md5(text)}\n')),
    ('for p in gz xz bz2 zst; do rpm2cpio $p.rpm; done', md5(text[:5000000] * 4)),
    ('column -t a', md5(table)),
    ('cat a | column -t', md5(table)),
    ('column -t -l 2 -N a,b -J a', md5(json_table)),
    (f'column -c {3 * wide} -S 3 a', md5(filled)),
    (f'column -x -c {3 * wide} -S 3 a', md5(rows)),
    ('curl -s --data-binary @a http://127.0.0.1:$PORT/', md5(f'POST {len(text)} {md5(text)}\n')),
    ('curl -s -d x=1 -d @a http://127.0.0.1:$PORT/', md5(f'POST {len(text) - len(lines) + 4} {md5("x=1&" + "".join(lines))}\n')),
    ("curl -s -d a=b --data-urlencode 'q=a b&é' --data-urlencode n@far --data-urlencode =x/y http://127.0.0.1:$PORT/",
     md5('POST %d %s\n' % (lambda b: (len(b), md5(b)))('a=b&q=' + quote('a b&é', safe='') + '&n=' + quote(far, safe='') + '&x%2Fy'))),
    ("curl -s --json '{}' http://127.0.0.1:$PORT/", md5(f'POST 2 {md5("{}")}\n')),
    ('curl -s -F f=@a -F g=h http://127.0.0.1:$PORT/form', md5(f'POST {len(text)} {md5(text)}\n')),
    ('wget -q -O - --post-file=a http://127.0.0.1:$PORT/', md5(f'POST {len(text)} {md5(text)}\n')),
    ('cp a $T/a; patch -s $T/a p; cat $T/a', md5(text2)),
    ('patch -s -R -o - b p', md5(text)),
    ('patch -s -o - a far', md5(text.replace(far_old, far_new))),
    ("split -n r/7 --filter='md5sum' a | sort", md5(''.join(sorted(md5('\n'.join(lines[i::7]) + '\n') + '  -\n' for i in range(7))))),
    ("printf '1\\n9\\n10\\n' | sort -cn; echo $?", md5('0\n')),
    ('curl -s -r 50000000-50000009 file://$PWD/a', md5(text[50000000:50000010])),
]
class Receiver(http.server.BaseHTTPRequestHandler):
    def do_PUT(self):
        n = left = int(self.headers['Content-Length'])
        h = hashlib.md5()
        if self.path == '/form':  # only the file that is in it
            body = self.rfile.read(left)
            left = 0
            begin = body.index(b'\r\n\r\n') + 4
            body = body[begin:body.index(b'\r\n--', begin)]
            n = len(body)
            h.update(body)
        while left:
            part = self.rfile.read(min(left, 1 << 16))
            left -= len(part)
            h.update(part)
        answer = f'{self.command} {n} {h.hexdigest()}\n'.encode()
        self.send_response(200)
        self.send_header('Content-Length', str(len(answer)))
        self.end_headers()
        self.wfile.write(answer)

    do_POST = do_PUT

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Receiver)
threading.Thread(target=server.serve_forever, daemon=True).start()
# all of the settings: the reference decoder has to take what comes out, over several windows
data = text[:9000000].encode() + os.urandom(3000000) + bytes(5000000) + text[:3000000].encode()
packed = [(level, form) for level in ('-0', '-1', '-3') for form in ('xz', 'lzma')]
with tempfile.TemporaryDirectory(prefix='cmdbox-small-') as d:
    for name, x in (('a', text), ('b', text2), ('p', hunks), ('far', far)):
        with open(f'{d}/{name}', 'w') as f:
            f.write(x)
    header = lambda n, k: b'\x8e\xad\xe8\x01' + bytes(4) + struct.pack('>II', n, k) + bytes(16 * n + k)
    part = text[:5000000].encode()
    zst = subprocess.run([t.box, 'zstd', '-c'], input=part, capture_output=True).stdout
    for name, x in (('gz', gzip.compress(part, 1)), ('xz', lzma.compress(part, preset=0)), ('bz2', bz2.compress(part)), ('zst', zst)):
        with open(f'{d}/{name}.rpm', 'wb') as f:
            f.write(b'\xed\xab\xee\xdb' + bytes(92) + header(3, 21) + bytes(3) + header(5, 1000) + x)
    os.mkdir(d + '/bin')
    for n in 'cat column cp curl diff echo head jq less lzma md5sum patch rpm2cpio sed sh shuf sort split strings tac wget xxd xz'.split():
        os.symlink(t.box, f'{d}/bin/{n}')

    def go(job):
        i, (cmd, want) = job
        os.mkdir(f'{d}/t{i}')
        p = subprocess.run([t.box, 'sh', '-c', f'{"" if "ulimit" in cmd else f"ulimit -v {LIMIT}; "}ulimit -c 0; {{ {cmd}; }} | md5sum'], cwd=d, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=200,
                           env={'PATH': d + '/bin', 'LC_ALL': 'C', 'T': f't{i}', 'TMPDIR': d, 'PORT': str(server.server_port)})
        for f in os.listdir(f'{d}/t{i}'):
            os.unlink(f'{d}/t{i}/{f}')
        return p.stdout[:32], p.stderr[:200]

    def pack(job):
        level, form = job
        p = subprocess.run([t.box, 'xz', level, '-c', '--format=' + form], input=data, capture_output=True, timeout=200)
        try:
            return lzma.decompress(p.stdout) == data
        except lzma.LZMAError as e:
            return str(e)
    with ThreadPoolExecutor(6) as pool:
        packs = pool.map(pack, packed)
        for (cmd, want), (out, err) in zip(cases, pool.map(go, enumerate(cases))):
            t.check(out == want and not err, cmd, out, want, err)
        for job, ok in zip(packed, packs):
            t.check(ok is True, f'xz {job}', ok, True, '')
    left = [f for f in os.listdir(d) if f.startswith('cmdbox')]
    t.check(not left, 'no temporary files left', left, [], '')
t.finish()
