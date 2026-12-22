"""IPv6 in ping, traceroute, nslookup, telnet, whois, rdate, ftpput, ntpd, wget, curl, route, netstat and ifconfig.
Runs in network namespaces of its own (needs root): client --- router --- server.
usage: ipv6_compat.py <cmdbox>"""
import os, re, shutil, socket, struct, subprocess, sys, tempfile, threading
from pathlib import Path

if os.geteuid() or not shutil.which('unshare') or not shutil.which('ip'):
    print('ipv6_compat: skipped (needs root, unshare and ip)')
    sys.exit(0)
if 'CMDBOX_NS' not in os.environ:   # everything below happens in throw-away namespaces
    os.environ['CMDBOX_NS'] = '1'
    os.execvp('unshare', ['unshare', '-n', '-m', sys.executable, os.path.abspath(__file__), os.path.abspath(sys.argv[1])])

binary = str(Path(sys.argv[1]).resolve())
fails, n = [], 0
env = {**os.environ, 'LC_ALL': 'C', 'TZ': 'UTC'}
for k in list(env):
    if k.lower().endswith('_proxy'):
        del env[k]
tmp = tempfile.mkdtemp(prefix='cmdbox-ipv6-')

def run(name, *args, inp=b'', timeout=20):
    r = subprocess.run(['bash', '-c', 'exec -a "$0" "$1" "${@:2}"', name, binary, *args],
                       input=inp, capture_output=True, timeout=timeout, env=env)
    r.out, r.err = r.stdout.decode(errors='replace'), r.stderr.decode(errors='replace')
    return r

def check(name, cond, r=None):
    global n
    n += 1
    if not cond:
        fails.append((name, (r.returncode, r.out, r.err) if r is not None else ''))

def match(name, r, pattern, rc=0):
    check(name, r.returncode == rc and re.search(pattern, r.out + r.err, re.S | re.M), r)

def ip(*a):
    subprocess.run(['ip', *a], check=True)

# ---- network: this namespace is the client; router and server are held by sleeping processes
holders = [subprocess.Popen(['unshare', '-n', 'sleep', '600']) for _ in range(2)]
def inside(k, *cmd):
    return ['nsenter', '-t', str(holders[k].pid), '-n', *cmd]
def ns_ready(k):
    return os.readlink(f'/proc/{holders[k].pid}/ns/net') != os.readlink('/proc/self/ns/net')
while not (ns_ready(0) and ns_ready(1)):
    pass
def sh(k, script):
    subprocess.run(inside(k, 'sh', '-ec', script) if k is not None else ['sh', '-ec', script], check=True)
try:
    ip('link', 'set', 'lo', 'up')
    ip('link', 'add', 'c0', 'type', 'veth', 'peer', 'name', 'r0', 'netns', str(holders[0].pid))
    sh(0, f'ip link set lo up; ip link add r1 type veth peer name s0 netns {holders[1].pid}; echo 1 > /proc/sys/net/ipv6/conf/all/forwarding; echo 0 > /proc/sys/net/ipv6/icmp/ratelimit;'
          'ip -6 addr add 2001:db8:a::1/64 dev r0 nodad; ip -6 addr add fe80::1/64 dev r0 nodad; ip -6 addr add 2001:db8:b::1/64 dev r1 nodad; ip link set r1 mtu 1400; ip link set r0 up; ip link set r1 up;'
          'ip addr add 10.9.0.1/24 dev r0; ip addr add 10.9.1.1/24 dev r1; echo 1 > /proc/sys/net/ipv4/ip_forward')
    sh(1, 'ip link set lo up; echo 0 > /proc/sys/net/ipv6/icmp/ratelimit; ip -6 addr add 2001:db8:b::2/64 dev s0 nodad; ip link set s0 mtu 1400; ip link set s0 up; ip -6 route add default via 2001:db8:b::1; ip addr add 10.9.1.2/24 dev s0; ip route add default via 10.9.1.1')
    ip('link', 'set', 'c0', 'up'); ip('addr', 'add', '10.9.0.2/24', 'dev', 'c0'); ip('route', 'add', 'default', 'via', '10.9.0.1')
    # ---- ifconfig, route
    r = run('ifconfig', 'c0', 'add', '2001:db8:a::2/64')
    check('ifconfig add', r.returncode == 0, r)
    match('ifconfig shows it', run('ifconfig', 'c0'), r'inet6 2001:db8:a::2  prefixlen 64  scopeid 0x0<global>')
    match('ifconfig bad address', run('ifconfig', 'c0', 'add', '2001:::5/64'), r'2001:::5', 255)
    r = run('route', '-A', 'inet6', 'add', 'default', 'gw', '2001:db8:a::1', 'metric', '7', 'dev', 'c0')
    check('route add default', r.returncode == 0, r)
    line = r'^\[::\]/0 +2001:db8:a::1 +UG +7 +\d+ +\d+ c0$'
    for args in (('route', '-n', '-A', 'inet6'), ('route', '-6n'), ('route', '--inet6'), ('netstat', '-rn', '-6'), ('netstat', '-A', 'inet6', '-r')):
        match(' '.join(args), run(*args), r'\AKernel IPv6 routing table\nDestination +Next Hop +Flag Met Ref Use If\n.*' + line)
    match('route stays IPv4 by default', run('route', '-n'), r'\AKernel IP routing table\n.*^0\.0\.0\.0 +10\.9\.0\.1')
    r = run('route', '-6', 'add', '2001:db8:c::/48', 'gw', '2001:db8:a::1')
    match('route add net', run('route', '-6'), r'^2001:db8:c::/48 +2001:db8:a::1 +UG +1 ')
    r = run('route', '-6', 'del', '2001:db8:c::/48', 'gw', '2001:db8:a::1')
    check('route del', r.returncode == 0 and '2001:db8:c::' not in run('route', '-6').out, r)
    match('route del again', run('route', '-6', 'del', '2001:db8:c::/48'), r'^SIOCDELRT: ', 7)
    match('route bad prefix length', run('route', '-6', 'add', '2001:db8::/129', 'dev', 'c0'), r'bad prefix length 129', 255)
    subprocess.run(['sleep', '2'])  # duplicate address detection
    # ---- name resolution: /etc files of our own
    for f, text in (('hosts', '127.0.0.1 localhost\n::1 localhost\n2001:db8:b::2 far6 dual\n10.9.1.2 far4 dual\n'),
                    ('resolv.conf', 'nameserver ::1\noptions timeout:1 attempts:1\n')):
        Path(tmp, f).write_text(text)
        target = os.path.realpath(f'/etc/{f}')
        subprocess.run(['mount', '--bind', f'{tmp}/{f}', target if os.path.exists(target) else f'/etc/{f}'], check=True)
    dns = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM); dns.bind(('::1', 53))
    zone = {('www.test', 28): socket.inet_pton(socket.AF_INET6, '2001:db8:b::2'), ('www.test', 1): bytes([10, 9, 1, 2]), ('v4.test', 1): bytes([10, 9, 1, 2]),
            ('1.' + '0.' * 19 + 'a.0.0.0.8.b.d.0.1.0.0.2.ip6.arpa', 12): b'\x06router\x04test\x00'}
    def dns_loop():
        while True:
            q, a = dns.recvfrom(2000)
            p, labels = 12, []
            while q[p]:
                labels.append(q[p + 1:p + 1 + q[p]].decode()); p += 1 + q[p]
            name, t = '.'.join(labels), struct.unpack('!H', q[p + 1:p + 3])[0]
            d = zone.get((name, t))
            code = 0 if d or any(z[0] == name for z in zone) else 3
            ans = b'\xc0\x0c' + struct.pack('!HHIH', t, 1, 60, len(d)) + d if d else b''
            dns.sendto(q[:2] + struct.pack('!HHHHH', 0x8580 | code, 1, bool(d), 0, 0) + q[12:p + 5] + ans, a)
    threading.Thread(target=dns_loop, daemon=True).start()
    # ---- ping
    for kind, groups in (('raw socket', '1 0'), ('datagram socket', '0 2147483647')):
        Path('/proc/sys/net/ipv4/ping_group_range').write_text(groups)
        r = run('ping', '-n', '-c', '2', '-i', '0.2', '::1')
        match(f'ping ::1 ({kind})', r, r'\APING ::1 \(::1\) 56 data bytes\n64 bytes from ::1: icmp_seq=1 ttl=64 time=[\d.]+ ms\n64 bytes from ::1: icmp_seq=2 ttl=64 time=[\d.]+ ms\n\n--- ::1 ping statistics ---\n2 packets transmitted, 2 received, 0% packet loss, time \d+ms\nrtt min/avg/max/mdev = ')
        match(f'ping -6 name ({kind})', run('ping', '-n', '-6', '-c', '1', 'far6'), r'PING far6 \(2001:db8:b::2\) 56 data bytes\n64 bytes from 2001:db8:b::2: icmp_seq=1 ttl=63 ')
        match(f'ping6 ({kind})', run('ping6', '-n', '-c', '1', 'dual'), r'\(2001:db8:b::2\)')
        match(f'ping prefers IPv6 ({kind})', run('ping', '-n', '-c', '1', 'dual'), r'\(2001:db8:b::2\)')
        match(f'ping -4 ({kind})', run('ping', '-n', '-4', '-c', '1', 'dual'), r'PING dual \(10\.9\.1\.2\) 56\(84\) bytes of data\.\n64 bytes from 10\.9\.1\.2: icmp_seq=1 ttl=63 ')
        match(f'ping by DNS over IPv6 ({kind})', run('ping', '-n', '-c', '1', 'www.test'), r'\(2001:db8:b::2\)')
        match(f'ping reverse name ({kind})', run('ping', '-c', '1', '2001:db8:a::1'), r'64 bytes from router\.test \(2001:db8:a::1\): icmp_seq=1 ')
        match(f'ping zone ({kind})', run('ping', '-c', '1', 'fe80::1%c0'), r'PING fe80::1%c0 \(fe80::1%c0\) 56 data bytes\n64 bytes from fe80::1%c0: ')
        match(f'ping -I interface ({kind})', run('ping', '-c', '1', '-I', 'c0', 'fe80::1'), r'PING fe80::1 \(fe80::1%c0\) from fe80::[0-9a-f:]+%c0 c0: 56 data bytes\n64 bytes from fe80::1%c0: ')
        match(f'ping -I address ({kind})', run('ping', '-n', '-c', '1', '-I', '2001:db8:a::2', 'far6'), r'from 2001:db8:a::2 : 56 data bytes\n64 bytes')
        match(f'ping multicast ({kind})', run('ping', '-n', '-c', '1', '-I', 'c0', 'ff02::1'), r'64 bytes from fe80::')
        match(f'ping -s ({kind})', run('ping', '-n', '-c', '2', '-i', '0.2', '-w', '2', '-s', '3000', 'far6'), r'(Packet too big: mtu=1400\n)?3008 bytes from 2001:db8:b::2: ')
        match(f'ping -s 0 ({kind})', run('ping', '-n', '-c', '1', '-s', '0', 'far6'), r'^8 bytes from 2001:db8:b::2: icmp_seq=1 ttl=63\n')
        match(f'ping -4 -s 0 ({kind})', run('ping', '-n', '-c', '1', '-s', '0', '10.9.1.2'), r'^8 bytes from 10\.9\.1\.2: icmp_seq=1 ttl=63\n')
        match(f'ping -t ({kind})', run('ping', '-n', '-c', '1', '-t', '1', '-W', '1', 'far6'), r'From 2001:db8:a::1 icmp_seq=1 Time exceeded: Hop limit\n.*1 packets transmitted, 0 received, \+1 errors, 100% packet loss', 1)
        match(f'ping -4 -t ({kind})', run('ping', '-n', '-c', '1', '-t', '1', '-W', '1', '10.9.1.2'), r'From 10\.9\.0\.1 icmp_seq=1 Time to live exceeded\n', 1)
        match(f'ping no route ({kind})', run('ping', '-n', '-c', '1', '-W', '1', '2001:db8:dead::1'), r'From 2001:db8:a::1 icmp_seq=1 Destination unreachable: No route\n', 1)
        match(f'ping absent neighbour ({kind})', run('ping', '-n', '-c', '1', '-W', '5', '2001:db8:a::77'), r'From 2001:db8:a::2 icmp_seq=1 Destination unreachable: Address unreachable\n', 1)
        match(f'ping wrong family ({kind})', run('ping', '-4', '-c', '1', '::1'), r'^ping: ::1: Address family for hostname not supported$', 2)
        match(f'ping unknown name ({kind})', run('ping', '-6', '-c', '1', 'none.test'), r'^ping: none\.test: Name or service not known$', 2)
        match(f'ping unknown interface ({kind})', run('ping', '-c', '1', '-I', 'nope0', '::1'), r'^ping: unknown iface: nope0$', 2)
    # ---- traceroute
    ms = r'  \d+\.\d{3} ms'
    match('traceroute', run('traceroute', '-n', 'far6'), r'\Atraceroute to far6 \(2001:db8:b::2\), 30 hops max, 80 byte packets\n 1  2001:db8:a::1(%s){3}\n 2  2001:db8:b::2(%s){3}\n\Z' % (ms, ms))
    match('traceroute6 -I', run('traceroute6', '-n', '-I', '-q', '1', 'dual'), r' 1  2001:db8:a::1%s\n 2  2001:db8:b::2%s\n\Z' % (ms, ms))
    match('traceroute names', run('traceroute', '-q', '1', '-m', '1', 'far6'), r' 1  router\.test \(2001:db8:a::1\)')
    match('traceroute no route', run('traceroute', '-n', '-q', '1', '-m', '2', '-w', '1', '2001:db8:dead::1'), r' 1  2001:db8:a::1%s !N\n\Z' % ms)
    match('traceroute -4', run('traceroute', '-4', '-n', 'dual'), r'\Atraceroute to dual \(10\.9\.1\.2\), 30 hops max, 60 byte packets\n 1  10\.9\.0\.1(%s){3}\n 2  10\.9\.1\.2(%s){3}\n\Z' % (ms, ms))
    match('traceroute -I -4', run('traceroute', '-4', '-I', '-n', '-q', '1', 'dual'), r' 1  10\.9\.0\.1%s\n 2  10\.9\.1\.2%s\n\Z' % (ms, ms))
    match('traceroute link-local', run('traceroute', '-n', '-q', '1', '-i', 'c0', 'fe80::1'), r'\(fe80::1%c0\).*\n 1  fe80::1%c0' + ms)
    # ---- nslookup
    match('nslookup over IPv6', run('nslookup', 'www.test'), r'\AServer:\t\t::1\nAddress:\t::1#53\n\nName:\twww\.test\nAddress: 10\.9\.1\.2\nName:\twww\.test\nAddress: 2001:db8:b::2\n')
    match('nslookup IPv6 server', run('nslookup', '-type=AAAA', 'www.test', '::1'), r'Address: 2001:db8:b::2\n')
    match('nslookup reverse', run('nslookup', '2001:db8:a::1'), r'^1\.(0\.){19}a\.0\.0\.0\.8\.b\.d\.0\.1\.0\.0\.2\.ip6\.arpa\tname = router\.test\.$')
    # ---- TCP and UDP services
    def serve(handler, host='::1', kind=socket.SOCK_STREAM):
        s = socket.socket(socket.AF_INET6 if ':' in host else socket.AF_INET, kind); s.bind((host, 0))
        if kind == socket.SOCK_STREAM:
            s.listen(4)
        def loop():
            while True:
                if kind == socket.SOCK_STREAM:
                    c, _ = s.accept()
                    with c:
                        handler(c)
                else:
                    handler(s)
        threading.Thread(target=loop, daemon=True).start()
        return str(s.getsockname()[1])
    now = struct.pack('>I', 1700000000 + 2208988800)
    match('rdate', run('rdate', '-p', '-P', serve(lambda c: c.sendall(now)), '::1'), r'\ATue Nov 14 22:13:20 2023\n')
    def udp_time(s):
        _, a = s.recvfrom(10); s.sendto(now, a)
    match('rdate -u', run('rdate', '-p', '-u', '-P', serve(udp_time, kind=socket.SOCK_DGRAM), '::1'), r'\ATue Nov 14 22:13:20 2023\n')
    match('whois', run('whois', '-h', '[::1]', '-p', serve(lambda c: c.sendall(b'got ' + c.recv(99))), 'example.test'), r'\Agot example\.test\r\n')
    port = serve(lambda c: c.sendall(b'hello\r\n'))
    match('telnet', run('telnet', '::1', port), r'\ATrying ::1\.\.\.\nConnected to ::1\.\n.*hello')
    p4 = serve(lambda c: c.sendall(b'four\r\n'), '127.0.0.1')
    match('telnet falls back to IPv4', run('telnet', 'localhost', p4), r'Trying ::1\.\.\.\n.*Trying 127\.0\.0\.1\.\.\.\nConnected to localhost\.\n.*four')
    match('telnet -6', run('telnet', '-6', 'localhost', p4), r'Trying ::1\.\.\.\ntelnet: Unable to connect to remote host: Connection refused\n\Z', 1)
    def ntp(s):
        q, a = s.recvfrom(100)
        s.sendto(bytes([0x24, 1]) + bytes(22) + q[40:48] + q[40:48] * 2, a)
    port = serve(ntp, kind=socket.SOCK_DGRAM)
    match('ntpd -w', run('ntpd', '-w', '-p', f'[::1]:{port}'), r'\A[+-]0\.\d{6}\n\Z')
    stored = {}
    def ftp(c):
        f = c.makefile('rwb', 0); f.write(b'220 hi\r\n'); d = None
        for l in f:
            cmd = l.split()[0].decode().upper(); stored.setdefault('cmds', []).append(cmd)
            if cmd == 'EPSV':
                d = socket.socket(socket.AF_INET6); d.bind(('::1', 0)); d.listen(1)
                f.write(b'229 ok (|||%d|)\r\n' % d.getsockname()[1])
            elif cmd in ('STOR', 'RETR'):
                f.write(b'150 go\r\n'); x, _ = d.accept()
                if cmd == 'STOR':
                    stored['data'] = b''.join(iter(lambda: x.recv(4096), b''))
                else:
                    x.sendall(stored['data'])
                x.close(); f.write(b'226 done\r\n')
            else:
                f.write({'USER': b'331 pw', 'PASS': b'230 in', 'TYPE': b'200 ok', 'SIZE': b'213 4', 'QUIT': b'221 bye'}.get(cmd, b'500 no') + b'\r\n')
    port = serve(ftp)
    r = run('ftpput', '-P', port, '::1', 'x', '-', inp=b'data')
    check('ftpput', r.returncode == 0 and stored.get('data') == b'data' and 'PASV' not in stored['cmds'], r)
    match('curl ftp', run('curl', '-s', f'ftp://[::1]:{port}/x'), r'\Adata\Z')
    def http(c):
        c.recv(4000); c.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nsix')
    port = serve(http)
    match('curl', run('curl', '-s', f'http://[::1]:{port}/'), r'\Asix\Z')
    match('curl -6', run('curl', '-s6', f'http://localhost:{port}/'), r'\Asix\Z')
    check('curl -4', run('curl', '-s', '-4', f'http://localhost:{port}/').returncode == 7)
    match('wget', run('wget', '-q', '-O', '-', f'http://[::1]:{port}/'), r'\Asix\Z')
    match('wget -6', run('wget', '-q', '-6', '-O', '-', f'http://localhost:{port}/'), r'\Asix\Z')
    check('wget -4', run('wget', '-q', '--inet4-only', '-t', '1', '-O', '-', f'http://localhost:{port}/').returncode == 4)
    # ---- the kernel without IPv6
    sh(None, 'echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6')
    match('dual host without IPv6', run('ping', '-n', '-c', '1', 'dual'), r'64 bytes from 10\.9\.1\.2: ')
    match('IPv6 address without IPv6', run('ping', '-n', '-c', '1', '2001:db8:b::2'), r'^ping: connect: (Network is unreachable|Cannot assign requested address)$', 2)
finally:
    for h in holders:
        h.terminate()
    shutil.rmtree(tmp, ignore_errors=True)
for name, info in fails:
    print('FAIL', name, info)
print(f'ipv6_compat: {n - len(fails)}/{n} passed')
sys.exit(bool(fails))
