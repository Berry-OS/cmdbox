# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""shuf column strings xxd watch flock setsid tree nc and the SHA-2 / BLAKE2b sums."""
import hashlib, json, os, pty, random, socket, subprocess, sys, tempfile, time

from reftools import Checks, reference

t = Checks('tools', sys.argv[1])
rnd = random.Random(7)
tmp = tempfile.TemporaryDirectory()
root = tmp.name


def put(name, data):
    path = os.path.join(root, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'wb') as f:
        f.write(data)
    return path


# ---------------------------------------------------------------- checksums
blob = put('blob', bytes(rnd.randrange(256) for _ in range(70001)))
put('empty', b'')
put('odd\nname', b'x')
t.expect('sha512sum', [], b'ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f  -\n', stdin=b'abc')
t.expect('sha384sum', [], b'cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7  -\n', stdin=b'abc')
t.expect('sha224sum', [], b'23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7  -\n', stdin=b'abc')
t.expect('b2sum', [], hashlib.blake2b(b'abc').hexdigest().encode() + b'  -\n', stdin=b'abc')
for name in ('sha224sum', 'sha384sum', 'sha512sum', 'b2sum'):
    for args in ([], ['--tag'], ['-b'], ['-z'], ['--tag', '-z']):
        t.same(name, args + ['blob', 'empty', 'odd\nname'], cwd=root)
    if name == 'b2sum':
        for args in (['-l', '256'], ['-l128', '--tag'], ['--length=8'], ['-l', '7'], ['--length', '0'], ['-l520']):
            t.same(name, args + ['blob', 'empty'], cwd=root)
    for args in ([], ['--tag']) + ((['-l', '160'], ['-l', '160', '--tag']) if name == 'b2sum' else ()):
        sums = t.applet(name, *args, 'blob', 'empty', 'odd\nname', cwd=root)[1]
        t.expect(name, ['-c'], b'blob: OK\nempty: OK\n\\odd\\nname: OK\n', stdin=sums, cwd=root)
        bad = sums.replace(b'a', b'b', 9)
        t.same(name, ['-c'], stdin=bad, cwd=root)
        t.same(name, ['-c', '--quiet', '--strict'], stdin=bad + b'nonsense\n', cwd=root)

# ---------------------------------------------------------------- shuf
seed = put('seed', bytes(rnd.randrange(256) for _ in range(1 << 16)))
lines = put('lines', b''.join(b'line %d\n' % i for i in range(500)))
for args in (['lines'], ['-n', '7', 'lines'], ['-i', '1-1000'], ['-i', '5-9', '-n', '3'], ['-r', '-n', '20', '-i', '0-3'], ['-e', 'a', 'b', 'c', 'd'], ['-z', '-e', 'a', 'b'],
             ['-r', '-n5', 'lines'], ['-i', '1-100000', '-n', '50'], ['-n0', 'lines'], ['empty'], ['-i', '3-2']):
    t.same('shuf', ['--random-source=seed'] + args, cwd=root)
for args in (['-i', '9-1'], ['-n', 'x'], ['-e', '-i1-2'], ['a', 'b'], ['-r', 'empty']):
    t.same('shuf', args, cwd=root)
rc, out, _ = t.applet('shuf', lines)
t.check(rc == 0 and sorted(out.split(b'\n')) == sorted(open(lines, 'rb').read().split(b'\n')) and out != open(lines, 'rb').read(), 'shuf is a permutation')
rc, out, _ = t.applet('shuf', '-i1-4000000000', '-n3')
t.check(rc == 0 and len(set(out.split())) == 3, 'shuf picks from a huge range at once', out)

# ---------------------------------------------------------------- column
table = b'a b  c\nlonger x\n\n  lead y z\n'
passwd = b'root:x:0:0:root:/root\nbin:x:1:1::/bin\n\xe6\x97\xa5\xe6\x9c\xac:x:2:2:wide:/\n'
for data in (table, passwd, b'', b'one\n', b''.join(b'item%d\n' % (i * i * i) for i in range(40)), b'\tx\ty\n1\t\t2\n'):
    for args in ([], ['-x'], ['-c', '40'], ['-x', '-c', '40'], ['-c', '5'], ['-S', '3', '-c', '50'], ['-t'], ['-t', '-s', ':'], ['-t', '-s', ':,', '-o', ' | '], ['-t', '-R', '1'], ['-t', '-L'],
                 ['-t', '-l', '2'], ['-t', '-s', '\t'], ['-t', '-o', '']):
        t.same('column', args, stdin=data)
    for args in (['-N', 'A,Bee,C,D,E,F'], ['-N', 'A,Bee,C,D,E,F', '-d'], ['-N', 'A,Bee,C,D,E,F', '-H', 'Bee,1'], ['-N', 'A,Bee,C,D,E,F', '-O', 'C,A'], ['-N', 'A,Bee,C,D,E,F', '-R', 'A,C'],
                 ['-N', 'A,Bee,C,D,E,F', '-J'], ['-N', 'A,Bee,C,D,E,F', '-J', '-n', 'x"y', '-O', 'D'], ['-N', 'A', '-J']):
        t.same('column', ['-t', '-s', ':'] + args, stdin=data)
t.same('column', ['-t', 'nothing-here'])

# ---------------------------------------------------------------- strings
mixed = b'\x00\x01hello\x00abc\x00tab\there\xff\xfeA\x00B\x00C\x00D\x00\x00\x00\x00E\x00F\x00G\x00H\x00\x00\x00\x00I\x00\x00\x00J\x00\x00\x00K\x00\x00\x00L\r\nnext line\x7f' + bytes(rnd.randrange(256) for _ in range(5000))
put('mixed', mixed)
for args in ([], ['-n', '6'], ['-2'], ['-t', 'x'], ['-td'], ['-o'], ['-f'], ['-w'], ['-e', 'l'], ['-eb'], ['-e', 'L'], ['-e', 'B'], ['-e', 'S'], ['-s', '|'], ['-n', '3', '-tx', '-el'], ['-a', '-w', '-n8']):
    t.same('strings', args + ['mixed'], cwd=root)
    t.same('strings', args + ['mixed', 'lines'], cwd=root)
t.same('strings', ['-n', '0', 'mixed'], cwd=root)

# ---------------------------------------------------------------- xxd (there is often no original: known output)
hello = b'Hello, world!\n\x00\x01\x02\xff'
t.expect('xxd', [], b'00000000: 4865 6c6c 6f2c 2077 6f72 6c64 210a 0001  Hello, world!...\n00000010: 02ff                                     ..\n', stdin=hello)
t.expect('xxd', ['-p'], b'48656c6c6f2c20776f726c64210a000102ff\n', stdin=hello)
t.expect('xxd', ['-g1', '-c8', '-l', '10', '-u'], b'00000000: 48 65 6C 6C 6F 2C 20 77  Hello, w\n00000008: 6F 72                    or\n', stdin=hello)
t.expect('xxd', ['-b', '-l7'], b'00000000: 01001000 01100101 01101100 01101100 01101111 00101100  Hello,\n00000006: 00100000' + b' ' * 47 + b' \n', stdin=hello)
t.expect('xxd', ['-e', '-l6'], b'00000000: 6c6c6548     2c6f                    Hello,\n', stdin=hello)
t.expect('xxd', ['-i'], b'  0x48, 0x69\n', stdin=b'Hi')
put('7a.b', b'Hi there, xxd')
t.expect('xxd', ['-i', '7a.b'], b'unsigned char __7a_b[] = {\n  0x48, 0x69, 0x20, 0x74, 0x68, 0x65, 0x72, 0x65, 0x2c, 0x20, 0x78, 0x78,\n  0x64\n};\nunsigned int __7a_b_len = 13;\n', cwd=root)
t.expect('xxd', ['-s', '-4', '-o', '16', 'blob'], (b'%08x: ' % (70001 - 4 + 16)) + b'%02x%02x %02x%02x' % tuple(open(blob, 'rb').read()[-4:]) + b' ' * 32 + b''.join(bytes([c]) if 32 <= c < 127 else b'.' for c in open(blob, 'rb').read()[-4:]) + b'\n', cwd=root)
t.expect('xxd', ['-a'], b'00000000: 0000 0000 0000 0000 0000 0000 0000 0000  ................\n*\n00000040: 41                                       A\n', stdin=b'\0' * 64 + b'A')
for args in ([], ['-p'], ['-c', '7'], ['-g1'], ['-g0'], ['-u'], ['-p', '-c0'], ['-a']):
    dump = t.applet('xxd', *args, 'blob', cwd=root)[1]
    back = t.applet('xxd', '-r', *[a for a in args if a == '-p'], stdin=dump)[1]
    t.check(back == open(blob, 'rb').read(), ['xxd -r', *args])
t.expect('xxd', ['-r'], b'\0\0\0\0AB', stdin=b'00000004: 4142  AB\n')
t.same('xxd', ['blob'], cwd=root)

# ---------------------------------------------------------------- tree
for name in ('tr/a/b/deep.txt', 'tr/a/z.c', 'tr/.hidden', 'tr/run.sh', 'tr/zz/é.txt'):
    put(name, b'12345')
os.chmod(root + '/tr/run.sh', 0o755)
os.symlink('a', root + '/tr/link')
os.makedirs(root + '/tr/void')
t.expect('tree', ['tr'], 'tr\n├── a\n│\u00a0\u00a0 ├── b\n│\u00a0\u00a0 │\u00a0\u00a0 └── deep.txt\n│\u00a0\u00a0 └── z.c\n├── link -> a\n├── run.sh\n├── void\n└── zz\n    └── é.txt\n\n6 directories, 4 files\n'.encode(), cwd=root)
t.expect('tree', ['-a', '-L', '1', '--charset=ascii', '--noreport', '-F', '--dirsfirst', 'tr'], b'tr/\n|-- a/\n|-- link -> a\n|-- void/\n|-- zz/\n|-- .hidden\n`-- run.sh*\n', cwd=root)
t.expect('tree', ['-d', '-i', '-f', '--noreport', 'tr'], b'tr\ntr/a\ntr/a/b\ntr/link -> a\ntr/void\ntr/zz\n', cwd=root)
t.expect('tree', ['-P', '*.c', '--prune', '--noreport', 'tr'], 'tr\n└── a\n    └── z.c\n'.encode(), cwd=root)
t.expect('tree', ['-I', 'a|v*|link', '-s', '--noreport', 'tr'], 'tr\n├── [          5]  run.sh\n└── [       4096]  zz\n    └── [          5]  é.txt\n'.encode().replace(b'[       4096]', b'[%11d]' % os.path.getsize(root + '/tr/zz')).replace(b'tr\n', b'[%11d]  tr\n' % os.path.getsize(root + '/tr'), 1), cwd=root)
rc, out, _ = t.applet('tree', '-J', 'tr', cwd=root)
try:
    doc = json.loads(out)
    t.check([e['name'] for e in doc[0]['contents']] == ['a', 'link', 'run.sh', 'void', 'zz'] and doc[1] == {'type': 'report', 'directories': 6, 'files': 4}, 'tree -J', out)
except ValueError:
    t.check(False, 'tree -J is JSON', out)
t.check(t.applet('tree', 'missing', cwd=root)[0] == 2, 'tree: missing directory')
t.same('tree', ['-a', 'tr'], cwd=root)

# ---------------------------------------------------------------- flock, setsid
box = t.box
for name in [t.box] + ([None] if reference('flock') else []):
    def lock(*args):
        return t.run([box, 'flock', *args] if name else [reference('flock'), *args], cwd=root)
    t.check(lock('lk', 'echo', 'hi')[:2] == (0, b'hi\n'), 'flock runs a command')
    t.check(lock('lk', '-c', 'exit 7')[0] == 7, 'flock -c status')
    t.check(lock('lk', 'no-such-command')[0] == 69, 'flock: unknown command')
    holder = subprocess.Popen([box, 'flock', 'lk', 'sh', '-c', 'echo ready; read x'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=root)
    holder.stdout.readline()
    t.check(lock('-n', 'lk', 'true')[0] == 1, 'flock -n on a held lock')
    t.check(lock('-n', '-E', '9', 'lk', 'true')[0] == 9, 'flock -E')
    begin = time.time()
    t.check(lock('-w', '0.3', 'lk', 'true')[0] == 1 and time.time() - begin > 0.25, 'flock -w')
    holder.communicate(b'\n')
    t.check(lock('-n', 'lk', 'true')[0] == 0, 'flock after release')
    t.check(lock('-s', '-n', '.', 'true')[0] == 0, 'flock on a directory')
t.check(t.run(['sh', '-c', f'exec 9>lk2; {box} flock -n 9 && echo got; {box} flock -n lk2 true || echo busy; {box} flock -u 9; {box} flock -n lk2 echo free'], cwd=root)[1] == b'got\nbusy\nfree\n', 'flock on a descriptor')
t.expect('flock', ['--fcntl', '-n', 'lk3', 'echo', 'ofd'], b'ofd\n', cwd=root)
script = 'import os; print(os.getsid(0) == os.getpid())'
t.expect('setsid', ['-w', sys.executable, '-c', script], b'True\n')
t.check(t.applet('setsid', '-f', '-w', 'sh', '-c', 'exit 5')[0] == 5, 'setsid -w status')
t.check(t.applet('setsid')[0] == 1, 'setsid without a program')


# ---------------------------------------------------------------- watch (on a terminal of its own)
def screen(*args, keys=b'', secs=3.0, until=None):
    pid, fd = pty.fork()
    if pid == 0:
        os.environ.update(TERM='xterm', LC_ALL='C.UTF-8')
        os.chdir(root)
        os.execv(box, [box, 'watch', *args])
    import fcntl, struct, termios, select
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 10, 80, 0, 0))
    out, end = b'', time.time() + secs
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            out += data
        if until and until in out and keys:
            os.write(fd, keys)
            keys = b''
    else:
        os.kill(pid, 15)
    status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    os.close(fd)
    return status, out


rc, out = screen('-n', '0.2', 'echo hello', keys=b'q', until=b'hello')
t.check(rc == 0 and b'Every 0.2s: echo hello' in out and b'hello' in out and b'\x1b[?1049l' in out, 'watch shows the output, q quits', rc, out)
rc, out = screen('-t', '-g', '-n', '0.1', 'date +%N')
t.check(rc == 0 and b'Every' not in out, 'watch -g -t', rc, out)
rc, out = screen('-e', '-n', '0.1', 'exit 3', keys=b'x', until=b'press a key')
t.check(rc == 3, 'watch -e', rc, out)
rc, out = screen('-n', '0.1', '-q', '3', '-x', 'echo', 'a  b')
t.check(rc == 0 and b'a  b' in out, 'watch -q -x', rc, out)


# ---------------------------------------------------------------- nc
def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def pair(server, client, a, b, wait=True):
    s = subprocess.Popen([box, 'nc', *server], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=root)
    time.sleep(0.3)
    c = subprocess.run([box, 'nc', *client], input=b, capture_output=True, timeout=10, cwd=root)
    try:
        out = s.communicate(a, timeout=5)
    except subprocess.TimeoutExpired:
        s.kill()
        out = s.communicate()
    return c.returncode, c.stdout, out[0]


port = str(free_port())
t.check(pair(['-l', port], ['-N', '127.0.0.1', port], b'', b'to server\n')[::2] == (0, b'to server\n'), 'nc TCP')
port = str(free_port())
with socket.socket() as srv:
    srv.bind(('127.0.0.1', int(port)))
    srv.listen(5)
    t.check(t.applet('nc', '-z', '127.0.0.1', port)[0] == 0, 'nc -z open')
    t.check(t.applet('nc', '-w1', '127.0.0.1', port, stdin=b'')[0] == 0, 'nc -w')
t.check(t.applet('nc', '-z', '127.0.0.1', port)[0] == 1, 'nc -z closed')
port = str(free_port())
t.check(pair(['-u', '-l', '-w1', '127.0.0.1', port], ['-u', '-w1', '127.0.0.1', port], b'', b'datagram')[::2] == (0, b'datagram'), 'nc UDP')
t.check(pair(['-U', '-l', 'sock'], ['-U', '-N', 'sock'], b'', b'unix')[::2] == (0, b'unix'), 'nc unix socket')
t.finish()
