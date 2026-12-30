"""Job control through a pseudo terminal: &, jobs, fg, bg, kill %n, Ctrl-Z, wait %n, disown.
usage: jobctl_compat.py <cmdbox> [sh|bash]   (fixed expectations modelled on bash output)"""
import os, pty, re, select, sys, time
from pathlib import Path

binary = str(Path(sys.argv[1]).resolve())
applet = sys.argv[2] if len(sys.argv) > 2 else 'sh'
PROMPT = 'PROMPT> '
fails = []


class Sh:
    def __init__(self):
        pid, fd = pty.fork()
        if pid == 0:
            os.environ['PS1'] = PROMPT
            os.environ['TERM'] = 'dumb'
            os.execv(binary, [binary, applet, *(['--norc'] if applet == 'bash' else []), '-i'])
        self.pid, self.fd = pid, fd
        self.buf = ''
        self.expect(PROMPT)

    def expect(self, text, timeout=8):
        end = time.time() + timeout
        while time.time() < end:
            if text in self.buf:
                i = self.buf.index(text) + len(text)
                out, self.buf = self.buf[:i], self.buf[i:]
                return out
            r, _, _ = select.select([self.fd], [], [], 0.2)
            if r:
                try:
                    d = os.read(self.fd, 4096)
                except OSError:
                    break
                if not d:
                    break
                self.buf += d.decode(errors='replace')
        raise TimeoutError('expected %r, got %r' % (text, self.buf))

    def run(self, line, timeout=8):
        os.write(self.fd, (line + '\n').encode())
        return self.expect(PROMPT, timeout).replace('\r', '')

    def send(self, data):
        os.write(self.fd, data)

    def close(self):
        try:
            os.write(self.fd, b'exit\n')
        except OSError:
            pass
        try:
            os.waitpid(self.pid, 0)
        except ChildProcessError:
            pass


def check(name, cond, info=''):
    if not cond:
        fails.append((name, info))


sh = Sh()
try:
    out = sh.run('sleep 30 &')
    check('bg start prints [1] pid', re.search(r'\[1\] \d+', out), out)
    out = sh.run('jobs')
    check('jobs running', re.search(r'\[1\]\+  Running {20}sleep 30 &', out), out)
    out = sh.run('jobs -p')
    check('jobs -p', re.search(r'\n\d+\n', out), out)
    out = sh.run('kill %1; wait %1; echo st=$?')
    check('wait killed job', 'st=143' in out, out)
    # a signal sent before the new process has set itself up must not get lost
    for _ in range(20):
        out = sh.run('sleep 30 & kill %1; wait %1; echo st=$?')
        check('kill right after start', 'st=143' in out, out)

    # a job that has ended stays known to the end of the line, and its status after that
    # (the original forgets it earlier and fails here when the machine is slow)
    out = sh.run('(exit 3) & read -t 0.3 x; wait %1; echo st=$?')
    check('ended before the wait', 'st=3' in out, out)
    out = sh.run('(exit 7) & command sleep 0.3; echo end')
    check('reported before the prompt', re.search(r'end\n\[1\]\+ .*7.*\n', out), out)
    out = sh.run('wait $!; echo st=$?')
    check('status of a reported job', 'st=7' in out, out)
    out = sh.run('(exit 4) & (command sleep 0.2; exit 5) & read -t 0.6 x; wait -n; echo a=$?; wait -n; echo b=$?')
    check('wait -n', {'a=4', 'b=5'} <= set(out.split()) or {'a=5', 'b=4'} <= set(out.split()), out)

    # part of a stopped pipeline has ended
    for how, status in (('wait', 0), ('wait %1', 6), ('fg', 6)):
        sh.send(b'command sleep 0.8 | (command sleep 1.6; exit 6)\n')
        time.sleep(0.4)
        sh.send(b'\x1a')
        sh.expect(PROMPT)
        out = sh.run(f'bg; command sleep 0.9; {how}; echo st=$?; jobs')
        check(f'{how}, half of the job has ended', f'st={status}' in out and 'Running' not in out, out)

    # an expansion error costs the rest of the line, not the shell
    out = sh.run('echo $((1/0)); echo sa""me')
    check('error drops the line', 'same' not in out, out)
    out = sh.run('echo st=$?')
    check('status after the error', 'st=1' in out, out)

    # stop with Ctrl-Z, list, resume in background, kill
    sh.send(b'sleep 40\n')
    time.sleep(0.5)
    sh.send(b'\x1a')
    out = sh.expect(PROMPT).replace('\r', '')
    check('ctrl-z stopped', re.search(r'\[\d\]\+  Stopped {20}sleep 40', out), out)
    out = sh.run('jobs')
    check('jobs stopped', re.search(r'\[\d\]\+  Stopped {20}sleep 40', out), out)
    out = sh.run('bg')
    check('bg resumes', re.search(r'\[\d\]\+ sleep 40 &', out), out)
    out = sh.run('jobs')
    check('jobs running after bg', 'Running' in out and 'sleep 40 &' in out, out)
    sh.run('kill %%')
    sh.run('wait; echo reaped')

    # foreground job interrupted by Ctrl-C
    sh.send(b'sleep 41\n')
    time.sleep(0.5)
    sh.send(b'\x03')
    sh.expect(PROMPT)
    out = sh.run('echo after=$?')
    check('ctrl-c ends foreground job', 'after=130' in out, out)

    # fg brings a stopped job back
    sh.send(b'sleep 1\n')
    time.sleep(0.3)
    sh.send(b'\x1a')
    sh.expect(PROMPT)
    out = sh.run('fg; echo fgst=$?', timeout=10)
    check('fg completes', 'sleep 1' in out and 'fgst=0' in out, out)

    # pipeline stop and resume
    sh.send(b'sleep 42 | cat\n')
    time.sleep(0.5)
    sh.send(b'\x1a')
    out = sh.expect(PROMPT).replace('\r', '')
    check('pipeline stopped', 'Stopped' in out and 'sleep 42 | cat' in out, out)
    sh.run('kill -CONT %1')
    sh.run('kill %1')
    sh.run('wait; echo reaped2')

    # several jobs: markers
    sh.run('sleep 50 &')
    sh.run('sleep 51 &')
    out = sh.run('jobs')
    check('job markers', re.search(r'\[\d\]-  Running {20}sleep 50 &', out) and re.search(r'\[\d\]\+  Running {20}sleep 51 &', out), out)
    out = sh.run('jobs -l')
    check('jobs -l has pid', re.search(r'\[\d\][+-] \d+ Running', out), out)
    sh.run('kill %2')
    sh.run('disown %1')
    out = sh.run('jobs')
    check('disown removes', 'sleep 50' not in out, out)
    out = sh.run('fg %9')
    check('fg unknown job', 'no such job' in out, out)
finally:
    sh.close()

if fails:
    for f in fails:
        print('FAIL', f)
    sys.exit(1)
print('job control checks passed')
