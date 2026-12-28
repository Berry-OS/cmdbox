# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""ip: next to iproute2 in network namespaces of its own; the network of the machine is not touched."""
import difflib, os, re, shutil, subprocess, sys, time

from reftools import Checks, reference

if 'IP_TEST_INSIDE' not in os.environ:
    env = dict(os.environ, IP_TEST_INSIDE='1')
    for how in (['-n'], ['-r', '-n']):
        # a mount namespace too, for the names of `ip netns`
        if shutil.which('unshare') and subprocess.run(['unshare', *how, '-m', 'true'], capture_output=True).returncode == 0:
            sys.exit(subprocess.run(['unshare', *how, '-m', sys.executable, *sys.argv], env=env).returncode)
    print('ip: skipped, no network namespaces here')
    sys.exit(0)

t = Checks('ip', sys.argv[1])
real = reference('ip')
subprocess.run(['mount', '-t', 'tmpfs', 'none', '/run'], check=False)
subprocess.run(['mount', '-t', 'sysfs', 'none', '/sys'], check=False)  # with the devices from here
for d in ('all', 'default'):
    with open(f'/proc/sys/net/ipv6/conf/{d}/accept_dad', 'w') as f:
        f.write('0')  # addresses are ready at once

SETUP = '''link set lo up
link add d0 address 02:00:00:00:00:06 type veth peer name p0 address 02:00:00:00:00:0a
link add d1 address 02:00:00:00:00:01 type veth peer name p1 address 02:00:00:00:00:0b
link set p0 up
link set p1 up
link add br0 address 02:00:00:00:00:02 type bridge
link add v0 address 02:00:00:00:00:03 type veth peer name v1 address 02:00:00:00:00:04
link set d1 alias "my dev" mtu 1400 up
link set v0 master br0
link set dev d0 up
link set br0 up
link set v0 up
link set v1 up txqueuelen 500
link set d1 arp off
link set d1 arp on multicast off
link set v1 promisc on allmulticast on
address add 10.0.0.1/24 dev d0
addr add 10.0.0.2/24 brd + dev d0 label d0:x
addr add 10.1.0.1 peer 10.1.0.2 dev d1
addr add 172.16.0.1/16 dev d0 scope link valid_lft 5000 preferred_lft 4000
addr add 10.0.9.1/24 dev v0 metric 50
a a 10.77.0.1/24 broadcast 10.77.0.9 dev v1 noprefixroute proto 3 valid_lft 50 preferred_lft 40
addr add fd00::1/64 dev d0 nodad
addr add fd00:1::1/64 dev d1 preferred_lft 0 nodad
addr add fd00:2::1 peer fd00:2::2 dev d1 nodad
addr add fd00:5::1/64 dev d0 nodad noprefixroute proto 99
addr add 10.20.0.1/8 brd 10.255.255.255 dev lo
addr replace 10.20.0.1/8 dev lo preferred_lft 500 valid_lft 600
route add default via 10.0.0.254 dev d0 proto static metric 100
route add 192.168.5.0/24 via 10.0.0.9 src 10.0.0.2
route add blackhole 10.9.0.0/16
route add unreachable 10.8.0.0/16 metric 7
route add prohibit 10.7/16
route add throw 10.11.0.0/255.255.0.0
route add 10.5.0.0/16 dev d1 scope link mtu 1200 advmss 1000
route add 10.4.0.0/16 via 10.0.0.77 onlink dev d0 realm 5
route add 10.3.0.1 dev d1 tos 0x10 window 1000 rtt 100ms initcwnd 10
route add 10.2.0.0/16 dev d1 mtu lock 1300 quickack 1 hoplimit 9 rto_min 5s congctl reno features ecn ssthresh 9
route replace 10.2.128.0/17 via 10.0.0.8
route change 10.2.128.0/17 via 10.0.0.7
route append 10.2.128.0/17 via 10.0.0.6
route add local 10.66.0.1 dev lo
-6 route add default via fd00::9 dev d0 metric 5
-6 route add 2001:db8::/32 dev d1 pref high
-6 route add unreachable 2001:db9::/32
-6 route add 2001:dba::/48 nexthop via fd00::2 nexthop via fd00::3 weight 3
-6 route add 2001:dbb::/48 via fd00::5 expires 900
neigh add 10.0.0.9 lladdr 02:aa:00:00:00:01 dev d0 nud permanent
neigh add 10.0.0.10 lladdr 02:aa:00:00:00:02 dev d0 nud stale
neigh add proxy 10.0.0.11 dev d0
neigh add fd00::9 lladdr 02:aa:00:00:00:03 dev d0 router nud permanent protocol static
neigh add 10.0.0.12 lladdr 02:aa:00:00:00:04 dev d0 nud noarp
neigh replace 10.0.0.12 lladdr 02:aa:00:00:00:05 dev d0
netns add one
link add o1 address 02:00:00:00:00:20 type veth peer name o2 address 02:00:00:00:00:21 netns one
link set o1 up'''

SHOW = '''addr
-s link
-s -s link show d0
-s addr show br0
link show type veth
link show type bridge up
link show up group default
-br addr
-br link
-br -4 addr show dev d0
-o addr
-o link
-o -s link show d1
-4 addr show dev d0
-6 addr
-6 addr show scope link
-j addr
-j addr show d0
-p -j link show d1
-j -br addr
-j -br link
-j -s -s link show d0
-d link show type veth
-d addr show v1
addr show to 10.0.0.0/8
addr show label d0*
addr show label d0:x
addr show scope link
addr show scope global dev d0 up
addr show dynamic
addr show permanent dev d1
addr show deprecated
addr show -deprecated dev d1
addr show secondary
addr show primary
addr show nodad
addr show master br0
addr show down
addr show nomaster
link show master br0
link show nomaster type veth
link show o1
-j link show o1
-0 addr show d0
-c addr
-c link show br0
-c -br addr
-c -br link
-c=never addr show d0
route
-4 route
-6 route
-d route
-d -6 route
-o route
-j route
-j -6 route
-j -p route show dev d0
-c route
-c neigh
-N route
route show table all
-6 route show table all
-j route show table all
route show table local
route show table main
route show table 100
route show dev d1
route show dev d0 proto kernel
route show proto static
route show root 10.0.0.0/8
route show match 10.0.0.5
route show exact 10.0.0.0/24
route show 10.0.0.0/8
route show default
route show 10.2.128.0/17
route show type blackhole
route show scope link
route show via 10.0.0.9
route show src 10.0.0.2
route show metric 7
route show to match 10.2.129.1
-6 route show 2001:dba::/48
-o -6 route show 2001:dba::/48
route get 10.6.1.1
route get 10.0.0.77 from 10.0.0.1
route get 10.9.0.1
route get 10.8.0.1
route get 10.7.0.1
route get 10.0.0.1
route get 127.0.0.1
route get 10.0.0.255
route get 224.0.0.1 dev d0
route get to 10.5.0.1 oif d1
route get fibmatch 10.5.0.1
route get 10.0.0.5 mark 5 uid 77 ipproto tcp sport 5 dport 80
route get fd00::5
route get 2001:db9::5
-j route get 192.168.5.5
-j route get 127.0.0.1
-d route get 10.5.0.1
route get 1.1.1.1/24
neigh
-4 neigh
-6 neigh
neigh show dev d0
neigh show proxy
neigh show nud all
neigh show nud permanent
neigh show nud stale nud noarp
neigh show 10.0.0.0/24
neigh show to fd00::9
-j neigh
-p -j neigh show dev d0
-br neigh
-o neigh
neigh get 10.0.0.9 dev d0
neigh get 10.0.0.99 dev d0
rule
-j rule
netns
-j netns list
netns identify
netns pids one
netns exec one sh -c 'exit 3'
netns exec one ip link
netns exec none true
-n one link
-n one -br addr
-netns one route
-n none link
tuntap'''

ERRORS = '''addr show nosuch
link set nosuch up
link add d0 type dummy
link add xx type nosuch
link add name
link del nosuch
link del
link set
link set d0 foo
link set d0 mtu 10
link set d0 mtu x
link set d0 address zz
link set d0 mtu
link set d0 master nosuch
link set d0 name d1
link show dev
link show foo bar
link foo
addr add 10.0.0.1/24 dev d0
addr del 10.99.0.1/24 dev d0
addr add 10.0.0.300/24 dev d0
addr add 10.0.0.3/24
addr add zz dev d0
addr add 1.2.3.4/99 dev d0
addr add 1.2.3.4 dev d0 foo
addr add 1.2.3.4 dev nosuch
addr add dev d0
addr show scope foo
addr show dev d0 dev d1
addr show to zz
addr foo
addr flush
route add 1.2.3.0/24 via 99.99.99.99
route del 1.2.3.0/24
route add 1.2.3.4/33 dev d0
route add zz
route add default
route add 1.1.1.1 dev nosuch
route add 1.1.1.1 dev d0 foo
route add 10.5.0.0/16 dev d1
route get
route get foo
route show table nosuch
route show proto nosuch
route show foo
route show dev nosuch
route flush
route foo
-4 route get fd00::1
neigh add
neigh add 1.1.1.1
neigh add 1.1.1.1 dev d0 lladdr zz
neigh del 10.0.0.99 dev d0
neigh show dev nosuch
neigh show foo
neigh flush
neigh foo
netns add one
netns del nosuch
netns add
netns foo
rule foo
rule add from 1.1.1.1
tuntap foo
tuntap add dev x
foo
-f foo link
-Q
-batch /nonexistent'''

CHANGES = '''route flush proto static
route del 10.2.128.0/17 via 10.0.0.6
route del 10.5.0.0/16
route del unreachable 10.8.0.0/16
-6 route del 2001:db8::/32
route flush 192.168.5.0/24
route flush root 10.7.0.0/16
-6 route flush dev d1
addr del 10.0.0.2/24 dev d0
addr flush dev d1 scope global
addr flush dev v1
-6 addr flush dev d0
neigh del 10.0.0.9 dev d0
neigh flush dev d0
neigh change 10.0.0.10 lladdr 02:aa:00:00:00:09 dev d0
link set v0 nomaster
link set d1 down
link set v1 name newname
link set newname address 02:00:00:00:00:77 mtu 1300
link set p1 netns one
-n one link set o2 up
-n one addr add 9.9.9.9/32 dev o2
link del d0
link del br0
netns delete one'''


def words(line):
    return [w[1:-1] if w[:1] in '\'"' else w for w in re.findall(r"'[^']*'|\"[^\"]*\"|\S+", line)]


def ip(which, line):
    return t.run([t.box, 'ip', *words(line)] if which == 'box' else [real, *words(line)])


def steady(b):
    """What changes by itself: counters of time, traffic, identifiers of namespaces."""
    s = b.decode('utf-8', 'replace')
    s = re.sub(r'(valid_lft|preferred_lft|expires) \d+sec', r'\1 Nsec', s)
    s = re.sub(r'("(?:valid_life_time|preferred_life_time|expires|used|confirmed|updated|bytes|packets|dropped)"):\s*\d+', lambda m: m[1] + ':N' if '4294967295' not in m[0] else m[0], s)
    s = re.sub(r'(?m)^( +\d+ +\d+ +\d+ +\d+ +\d+ +\d+ ?)$', 'counters', s)
    s = re.sub(r'(?<=\\) +\d+ +\d+ +\d+ +\d+ +\d+ +\d+ (?=\\|\n)', 'counters', s)
    s = re.sub(r'used \d+/\d+/\d+', 'used N', s)
    s = re.sub(r'ref \d+ ?', '', s)
    s = re.sub(r'(bridge_slave state).*?(numtxqueues)', r'\1 \2', s)  # only the main settings are shown
    return s


def normal(r):
    return r[0], steady(r[1]), r[2].decode('utf-8', 'replace')


def differ(a, b):
    """The lines in which two answers differ."""
    show = lambda r: [str(r[0]), *r[1].replace('},{', '}\n,{').split('\n'), *r[2].split('\n')]
    return '\n     '.join(l for l in difflib.unified_diff(show(a), show(b), lineterm='', n=0) if l[:2] not in ('--', '++', '@@'))


def compare(line, strict=True):
    a, b = normal(ip('real', line)), normal(ip('box', line))
    if a != b and 'pref' in str(a):  # a lifetime ran out in between
        a, b = normal(ip('real', line)), normal(ip('box', line))
    t.check(a == b if strict else a[:2] == b[:2], 'ip ' + line + '\n     ' + differ(a, b))


def world():
    """Everything there is, as the original shows it."""
    a = None
    for _ in range(40):  # until the kernel has finished
        b, a = a, look()
        if a == b and 'tentative' not in str(a):
            break
        time.sleep(0.05)
    return a


def look():
    r = []
    for l in ('-d link', 'addr', 'route show table all', '-d -6 route show table all', 'neigh show nud all', 'neigh show proxy', '-n one addr', 'netns'):
        s = steady(t.run([real, *l.split()])[1])
        r.append(re.sub(r'(?m)^(\d+): |link-netns\S* \S+|@if\d+|link/ether [0-9a-f:]+ .*permaddr|numtxqueues.*|bridge forward.*|bridge_slave.*|ff02::.*NOARP *\n?', '', s).rstrip('\n'))
        r[-1] = '\n'.join(sorted(r[-1].split('\n'))) if 'route' in l or 'neigh' in l else r[-1]
    return r


def clear():
    for d in re.findall(r'(?m)^\d+: ([^:@]+)', t.run([real, 'link'])[1].decode()):
        if d != 'lo':
            t.run([real, 'link', 'del', d])
    t.run([real, 'addr', 'flush', 'dev', 'lo'])
    t.run([real, 'link', 'set', 'lo', 'down'])
    t.run([real, 'route', 'flush', 'root', '0/0'])
    t.run([real, '-6', 'route', 'flush', 'root', '::/0'])
    t.run([real, 'netns', 'del', 'one'])


if real is None:
    # no original: the setup has to work, and a few things have to show
    for l in SETUP.split('\n'):
        ip('box', l)
    t.check(b'inet 10.0.0.1/24 scope global d0\n' in ip('box', 'addr show d0')[1], 'addr show')
    t.check(ip('box', 'route show 10.8.0.0/16')[1] == b'unreachable 10.8.0.0/16 metric 7 \n', 'route show')
    t.finish()

# the same setup by both has to leave the same state behind
states = []
for who in ('real', 'box'):
    clear()
    out = []
    for l in SETUP.split('\n'):
        r = ip(who, l)
        out.append((l, r[0], r[2]))
    time.sleep(2.3)  # duplicate address detection
    states.append((out, world()))
for a, b in zip(states[0][0], states[1][0]):
    t.check(a == b, 'setup: ip ' + a[0], a, b)
for a, b in zip(states[0][1], states[1][1]):
    t.check(a == b, 'state after the setup', differ((0, a, ''), (0, b, '')))

for l in SHOW.split('\n'):
    compare(l)
for l in ERRORS.split('\n'):
    compare(l)

after = []
for who in ('real', 'box'):
    clear()
    for l in SETUP.split('\n'):
        ip('real', l)
    time.sleep(2.3)
    steps = []
    for l in CHANGES.split('\n'):
        r = ip(who, l)
        if 'netns del' in l:
            time.sleep(0.4)  # the devices go later
        steps.append((l, normal(r), world()))
    after.append(steps)
for a, b in zip(*after):
    t.check(a == b, 'change: ip ' + a[0], a[1], b[1], *[differ((0, x, ''), (0, y, '')) for x, y in zip(a[2], b[2]) if x != y])

# -batch
script = b'link add q0 type veth peer name q1\n# comment\n\naddr add 10.50.0.1/24 dev q0\nfoo\naddr add 10.50.0.2/24 dev q0\n'
for force in ([], ['-force']):
    a = []
    for cmd in ([real], [t.box, 'ip']):
        r = t.run([*cmd, *force, '-batch', '-'], stdin=script)
        a.append((r[0], r[1], r[2], normal(t.run([real, '-br', '-4', 'addr', 'show', 'q0']))))
        t.run([real, 'link', 'del', 'q0'])
    t.check(a[0] == a[1], 'ip -batch', *a)

# monitor
got = []
for cmd in ([real], [t.box, 'ip']):
    p = subprocess.Popen([*cmd, 'monitor', 'link', 'address', 'route', 'label'], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    time.sleep(0.4)
    for l in ('link add q0 address 02:00:00:00:00:50 type veth peer name q1 address 02:00:00:00:00:51', 'addr add 10.50.0.1/24 dev q0', 'link set q0 up', 'link set q1 up', 'addr del 10.50.0.1/24 dev q0', 'link del q0'):
        ip('real', l)
        time.sleep(0.1)
    time.sleep(0.3)
    p.terminate()
    got.append(re.sub(r'(?m)^(\[\w+\])?(Deleted )?\d+: ', r'\1\2', steady(p.communicate()[0])))
t.check(got[0] == got[1], 'ip monitor\n     ' + differ((0, got[0], ''), (0, got[1], '')))

if os.path.exists('/dev/net/tun'):
    for line in ('tuntap add dev t0 mode tun user 0', 'tuntap add t1 mode tap group 0 vnet_hdr pi', 'tuntap add mode tap', 'tuntap add dev t0 mode tun'):
        r = ip('box', line)
        t.check(r[0] == (1 if line.endswith('t0 mode tun') else 0), 'ip ' + line, r)
    for l in ('tuntap', '-j tuntap', '-d link show type tun'):
        compare(l)
    t.check(ip('box', 'tuntap del t0 mode tun')[0] == 0 and b't0' not in ip('real', 'link')[1], 'tuntap del')
t.finish()
