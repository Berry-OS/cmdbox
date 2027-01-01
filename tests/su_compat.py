"""su from a setuid copy, in a root directory of its own.  Needs root.  usage: su_compat.py <cmdbox>"""
import os, pty, re, select, shutil, subprocess, sys, tempfile, time
from pathlib import Path
binary = str(Path(sys.argv[1]).resolve())
if os.geteuid(): sys.exit('su_compat.py needs root')
fails = []; n = 0
def check(name, cond, info=''):
    global n
    n += 1
    if not cond: fails.append((name, info))
d = tempfile.mkdtemp()                 # not on a file system mounted nosuid
try:
    os.chmod(d, 0o755)
    for x in 'bin etc dev root home/alice'.split(): os.makedirs(f'{d}/{x}')
    shutil.copy(binary, d + '/bin/cmdbox'); os.chmod(d + '/bin/cmdbox', 0o755)
    for x in 'sh id env cat echo passwd pwd ls'.split(): os.symlink('cmdbox', f'{d}/bin/{x}')
    shutil.copy(binary, d + '/bin/su'); os.chmod(d + '/bin/su', 0o4755)
    os.symlink('su', d + '/bin/cat2'); os.symlink('su', d + '/bin/idsu')
    os.mknod(d + '/dev/null', 0o20666, os.makedev(1, 3)); os.mknod(d + '/dev/tty', 0o20666, os.makedev(5, 0))
    for x in ('null', 'tty'): os.chmod(f'{d}/dev/{x}', 0o666)
    os.chown(d + '/home/alice', 1000, 1000); os.chmod(d + '/root', 0o700)
    Path(d + '/etc/passwd').write_text('root:x:0:0:root:/root:/bin/sh\nalice:x:1000:1000::/home/alice:/bin/sh\nbob:x:1001:1001::/:/bin/sh\nsvc:x:1002:1002::/:/bin/nologin\n')
    Path(d + '/etc/group').write_text('root:x:0:\nalice:x:1000:\nbob:x:1001:\nextra:x:2000:bob\n')
    Path(d + '/etc/shells').write_text('/bin/sh\n')
    base = 'root:!unprovisioned:19000::::::\nalice::19000:0:99999:7:::\nbob:!:19000:0:99999:7:::\nsvc:!:19000::::::\n'
    shadow = Path(d + '/etc/shadow'); shadow.write_text(base); shadow.chmod(0)
    def run(args, uid=1000, answers=(), env=None, exe='/bin/su', close=False, name=None):
        pid, fd = pty.fork()
        if pid == 0:
            try:
                os.chroot(d); os.chdir('/'); os.setgroups([]); os.setgid(uid); os.setuid(uid)
                if close: os.close(0); os.close(1); os.close(2)
                os.execve(exe, [name or os.path.basename(exe)] + args, {'PATH': '/bin', 'TERM': 'x', **(env or {})})
            finally: os._exit(99)
        out = b''; left = list(answers); end = time.time() + 15; seen = 0
        while time.time() < end:
            if left and re.search(rb'assword: $', out[seen:]):
                seen = len(out); time.sleep(.1); os.write(fd, left.pop(0).encode() + b'\n')
            if not select.select([fd], [], [], .2)[0]: continue
            try: b = os.read(fd, 4096)
            except OSError: break
            if not b: break
            out += b
        os.close(fd); st = os.waitpid(pid, 0)[1]
        return os.waitstatus_to_exitcode(st), out.decode(errors='replace').replace('\r', '')
    rc, o = run(['-c', 'id -u'], answers=['x'])
    check('no password is set: refused', rc == 1 and 'failure' in o and 'no password for root' not in o, (rc, o))
    Path(d + '/etc/su-first-password').write_text('')
    rc, o = run(['-c', 'id -u'], answers=['one', 'two'])
    check('two that differ', rc == 1 and shadow.read_text() == base, (rc, o))
    rc, o = run(['-c', 'id -u'], answers=['', ''])
    check('an empty one', rc == 1 and shadow.read_text() == base, (rc, o))
    rc, o = run(['-c', 'id -u'], close=True)
    check('closed descriptors', rc != 0 and shadow.read_text() == base, (rc, o))
    rc, o = run(['bob', '-c', 'id -u'], answers=['', ''])
    check('the first password is for root only', rc == 1 and shadow.read_text() == base, (rc, o))
    rc, o = run(['-c', '/bin/id -u; echo $HOME $PATH'], answers=['Geheim 1', 'Geheim 1'])
    check('the first password', rc == 0 and '\n0\n/root /usr/local/sbin' in o, (rc, o))
    check('shadow is written', re.match(r'root:\$6\$\S+:2\d{4}:', shadow.read_text()) and shadow.read_text().split('\n')[1:] == base.split('\n')[1:], shadow.read_text())
    check('shadow keeps its mode', shadow.stat().st_mode & 0o7777 == 0)
    rc, o = run(['-c', '/bin/id'], answers=['Geheim 1']); check('the right password', rc == 0 and 'uid=0(root) gid=0(root)' in o, (rc, o))
    check('no echo', 'Geheim' not in o, o)
    t = time.time(); rc, o = run(['-c', '/bin/id'], answers=['Geheim 2']); check('a wrong one', rc == 1 and 'uid' not in o and time.time() - t >= 2, (rc, o))
    rc, o = run(['bob'], answers=['']); check('a locked user', rc == 1, (rc, o))
    rc, o = run(['alice', '-c', 'id'], uid=1001, answers=['']); check('a user without a password', rc == 1 and 'uid' not in o, (rc, o))
    rc, o = run(['nobody']); check('an unknown user', rc == 1 and 'does not exist' in o, (rc, o))
    bad = {'LD_PRELOAD': 'x', 'LD_LIBRARY_PATH': '/home', 'BASH_ENV': '/x', 'ENV': '/x', 'MINE': '1', 'PATH': '/home/alice:/bin'}
    rc, o = run(['-c', '/bin/env'], answers=['Geheim 1'], env=bad)
    check('environment', rc == 0 and 'MINE=1' in o and not re.search('LD_|BASH_ENV|^ENV=|alice', o, re.M), (rc, o))
    rc, o = run(['-', '-c', '/bin/env; /bin/pwd'], answers=['Geheim 1'], env=bad)
    check('a login', rc == 0 and 'MINE' not in o and 'USER=root' in o and '\n/root\n' in o, (rc, o))
    rc, o = run(['-', 'bob', '-c', '/bin/id'], uid=0); check('root asks nobody', rc == 0 and 'uid=1001(bob)' in o and '2000(extra)' in o and '0(root)' not in o, (rc, o))
    rc, o = run(['bob', '-c', 'echo $1 $2', 'x', 'a', 'b'], uid=0); check('arguments for the shell', rc == 0 and 'a b' in o, (rc, o))
    rc, o = run(['-s', '/bin/sh', 'svc', '-c', '/bin/id'], uid=0); check('-s', rc == 0 and 'uid=1002' in o, (rc, o))
    rc, o = run(['-c', 'exit 7'], uid=0); check('exit status', rc == 7, (rc, o))
    for nm, a in (('cat', ['/etc/shadow']), ('sh', ['-c', 'cat /etc/shadow; id']), ('cmdbox', ['cat', '/etc/shadow']), ('id', []), ('bash', ['-p', '-c', 'id']), ('-su', ['-c', 'id'])):
        rc, o = run(a, name=nm, answers=['x']); check('by the name ' + nm, '$6$' not in o and 'uid=0' not in o and 'euid=0' not in o, (rc, o))
    rc, o = run(['-c', 'id'], exe='/bin/cmdbox', name='su'); check('without setuid', rc == 1 and 'setuid' in o, (rc, o))
finally: shutil.rmtree(d)
for f in fails: print('FAIL', *f)
print(f'su: {n - len(fails)} of {n} ok'); sys.exit(bool(fails))
