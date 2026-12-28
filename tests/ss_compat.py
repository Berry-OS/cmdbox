# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""ss: next to iproute2 in a network namespace of its own, with sockets of every kind."""
import difflib, fcntl, os, pty, re, shutil, socket, struct, subprocess, sys, tempfile, termios, time

from reftools import Checks, reference

if 'SS_TEST_INSIDE' not in os.environ:
    env = dict(os.environ, SS_TEST_INSIDE='1')
    for how in (['-n'], ['-r', '-n']):
        if shutil.which('unshare') and subprocess.run(['unshare', *how, 'true'], capture_output=True).returncode == 0:
            sys.exit(subprocess.run(['unshare', *how, sys.executable, *sys.argv], env=env).returncode)
    print('ss: skipped, no network namespaces here')
    sys.exit(0)

t = Checks('ss', sys.argv[1])
real = reference('ss')
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:  # lo up
    fcntl.ioctl(s, 0x8914, struct.pack('16sH14x', b'lo', 0x49))

keep = []


def new(family, kind=socket.SOCK_STREAM, protocol=0, bind=None, listen=None, connect=None):
    s = socket.socket(family, kind, protocol)
    keep.append(s)
    if family in (socket.AF_INET, socket.AF_INET6):
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if bind is not None:
        s.bind(bind)
    if listen is not None:
        s.listen(listen)
    if connect is not None:
        s.connect(connect)
    return s


V4, V6, UNIX = socket.AF_INET, socket.AF_INET6, socket.AF_UNIX
TCP, UDP = socket.SOCK_STREAM, socket.SOCK_DGRAM
where = tempfile.mkdtemp()
web = new(V4, bind=('127.0.0.1', 8080), listen=5)
ssh = new(V4, bind=('0.0.0.0', 22), listen=128)
new(V6, bind=('::', 443), listen=10)
six = new(V6)
six.setsockopt(41, 26, 1)  # IPV6_V6ONLY
six.bind(('::1', 9999))
six.listen(1)
a = new(V4, bind=('127.0.0.1', 40001), connect=('127.0.0.1', 8080))
keep.append(web.accept()[0])
a.send(b'x' * 100)
a.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
a.setsockopt(socket.SOL_SOCKET, socket.SO_MARK, 7) if os.getuid() == 0 else None
b = new(V6, bind=('::1', 40002), connect=('::1', 9999))
keep.append(six.accept()[0])
b.shutdown(1)
new(V6, bind=('::', 40003), connect=('::ffff:127.0.0.1', 22))
keep.append(ssh.accept()[0])
d = new(V4, bind=('127.0.0.1', 40004), connect=('127.0.0.1', 8080))
e = web.accept()[0]
d.close()
time.sleep(0.05)
e.close()
new(V4, bind=('127.0.0.1', 40005), connect=('127.0.0.1', 8080))
free = new(V4, bind=('127.0.0.1', 0), listen=3)  # a port chosen by the kernel
f = new(V4)
f.setsockopt(socket.IPPROTO_IP, socket.IP_TOS, 0x20)
f.bind(('127.0.0.1', 7777))
f.listen(1)
new(V4, UDP, bind=('0.0.0.0', 68))
new(V4, UDP, bind=('127.0.0.1', 40010), connect=('127.0.0.1', 53))
new(V6, UDP, bind=('::1', 5353))
g = new(V4, UDP)
g.setsockopt(1, 25, b'lo')
g.bind(('0.0.0.0', 7000))
new(V4, socket.SOCK_RAW, 1)
new(V6, socket.SOCK_RAW, 58)
hall = new(UNIX, bind='\0abstract-name', listen=7)
new(UNIX, connect='\0abstract-name')
keep.append(hall.accept()[0])
new(UNIX, UDP, bind=where + '/x.sock')
keep.extend(socket.socketpair(UNIX, socket.SOCK_SEQPACKET))
new(socket.AF_NETLINK, socket.SOCK_RAW, 0, bind=(0, 0x11))
try:
    new(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x800), bind=('lo', 0x800))
    new(socket.AF_PACKET, UDP, 0)
except PermissionError:
    pass
child = subprocess.Popen(['sleep', '100'], pass_fds=[web.fileno()])  # two owners
time.sleep(0.3)

LINES = '''
-a
-l
-x
-0
-0t
-0x
-4u
-f netlink
-w
-u
-ux
-d
-0l
-f netlink -l
-ul
-tl
-f link -a
-f unix -l
-tan
-tlnp
-tanp
-tane
-tano
-tanm
-tani
-tai
-taneimop
-Otaneimop
-tanT
-tuln
-uan
-uanm
-uane
-uanp
-wan
-wane
-xan
-xanp
-xane
-0an
-0anpe
-s
-s -t
-tlnH
-6 -tan
-4 -an
-n -t -4 -6
-f inet -an
-Ha -f inet6
-f netlink -an
-f netlink -anp
-f netlink -anpe
-A tcp,udp -an
-A inet -l
-an -A raw,unix_stream
-an -A packet_raw
-n -A packet_raw
-an -A all,!tcp,!netlink
-t -A udp -a
-tan state time-wait
-tan state fin-wait-1 state close-wait
-tan state connected
-tan state synchronized
-tan state bucket
-tan state big
-tan state all
-tan state closed
-tn state listening
-tan exclude listening
-tan exclude listening exclude time-wait
-tan sport = :8080
-tan ( dport = :8080 or sport = :22 )
-tan not sport :8080
-tan dst 127.0.0.1
-tan src 127.0.0.0/8
-tan src 127/8
-tan src 127.0.0.1/31
-tan src 0.0.0.0
-tan dst [::1]
-tan src [::1]:9999
-tan src 127.0.0.1:8080
-tan src :9999
-tan src *:9999
-tan sport >= :40000 and sport <= 40003
-tan sport gt 40000 and sport lt 40003
-tan sport neq 22
-tan sport != 22
-tan sport = :ssh
-tan sport = https
-tan src 127.0.0.1:ssh
-ti sport = 8080
-tn dst = 127.0.0.1:22
-uan dev = lo
-uan dev != lo
-tn sport = 22 or sport = 8080 and dport = 40001
-tn sport = 22 or ( sport = 8080 and dport = 40001 )
-tn sport = 22 | sport = 8080 & dport = 40001
-tn sport = 22 || sport = 8080 && dport = 40001
-tn not ( sport = 22 or sport = 8080 )
-tn ! sport = 22
-tn dst 127.0.0.1 sport 22
-tan fwmark = 7
-tan fwmark = 0x7/0xff
-tan fwmark != 7
-tan autobound
-tan autobound or sport = 22
-a src 127.0.0.1
-xan src @abstract*
-xan dst foo
-xa sport = 5
-xl
-QtanO
-Otanmi
-t --no-queues -n
-t -a
-B
-tanb
-tan --tos
-tan --cgroup
--inet-sockopt -tan
--inet-sockopt -Otan
--tcp --all --numeric
--listening --tcp --numeric --processes
state established -tn
-tn -K sport = 1
'''.strip('\n').split('\n')
ERRORS = '''-tan state foo
-tan state
-tan foo bar
-tan sport eq
-tan sport =
-tan ( sport = 5
-tan sport = 5 )
-tan dport = :foo
-tan dst 1.2.3.4/33
-K state foo
--foo
-A foo
-f foo
-y
-A'''.split('\n')


def words(line):
    return line.replace('( ', '( ').split()


def steady(d):
    s = d.decode('utf-8', 'replace')
    own = re.compile(r'(?m)^.*(rtnl|tcpdiag):(ss|cmdbox\S*)/\d+.*\n')
    s = own.sub('', s)
    s = re.sub(r'(?m)^Total: \d+', 'Total: N', s)  # the sockets of ss itself too
    if re.search(r'timer|rto:|skmem|lastsnd', s):
        s = re.sub(r'(lastsnd|lastrcv|lastack):\d+ ?', '', s)
        s = re.sub(r'timer:\((\w+),[\d.a-z]+', r'timer:(\1,N', s)
        s = re.sub(r' +', ' ', s)
    return s


def differ(a, b):
    show = lambda r: [str(r[0]), *r[1].split('\n'), *r[2].split('\n')]
    return '\n     '.join(l for l in difflib.unified_diff(show(a), show(b), lineterm='', n=0) if l[:2] not in ('--', '++', '@@'))


def run(cmd, line):
    r = t.run([*cmd, *words(line)])
    return r[0], steady(r[1]), r[2].decode('utf-8', 'replace')


def screen(cmd, line, width):
    """What a terminal of this width gets."""
    pid, fd = pty.fork()
    if pid == 0:
        time.sleep(0.1)
        os.execv(cmd[0], [*cmd, *line.split()])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('4H', 25, width, 0, 0))
    got = b''
    while True:
        try:
            d = os.read(fd, 65536)
        except OSError:
            break
        if not d:
            break
        got += d
    os.waitpid(pid, 0)
    os.close(fd)
    return got.decode()


box = [t.box, 'ss']
try:
    if real is None:
        t.check(re.search(r'(?m)^LISTEN +\d+ +5 +127\.0\.0\.1:8080 +0\.0\.0\.0:\* ', run(box, '-tan')[1]), 'ss -tan')
        t.check('pid=%d,' % os.getpid() in run(box, '-tnlp sport = 443')[1], 'ss -p')
        t.check(run(box, '-Htn dport = 22')[1].count('\n') == 1, 'a filter')
    else:
        for line in LINES:
            x, y = run([real], line), run(box, line)
            if x != y:  # something ended in between
                x, y = run([real], line), run(box, line)
            t.check(x == y, 'ss ' + line + '\n     ' + differ(x, y))
        for line in ERRORS:
            x, y = run([real], line), run(box, line)
            first = lambda r: (r[0], r[1], re.sub(r'(?s)\nUsage.*', '', r[2]))
            t.check(first(x) == first(y), 'ss ' + line + '\n     ' + differ(first(x), first(y)))
        for width in (40, 62, 80, 100, 133, 200):
            for line in ('-tan', '-tanp', '-tuln', '-xanp', '-Q -tan', '-tane sport = 22'):
                x, y = (screen(c, line, width) for c in ([real], box))
                t.check(x == y, f'ss {line}, {width} columns\n     ' + differ((0, x, ''), (0, y, '')))
finally:
    child.kill()
    for s in keep:
        s.close()
    shutil.rmtree(where)
t.finish()
