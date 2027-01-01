"""Interactive bash through a pseudo terminal: editing keys, history, completion, prompts, startup files.
usage: bash_interactive.py <cmdbox> [--real]   (fixed expectations modelled on bash)"""
import os, pty, re, select, shutil, signal, struct, sys, tempfile, time
import fcntl, termios
from pathlib import Path

binary = str(Path(sys.argv[1]).resolve())
reference = len(sys.argv) > 2 and sys.argv[2] == '--real'  # check the expectations with the real bash
fails, count = [], 0
work = Path(tempfile.mkdtemp())
MARK = 'READY> '


class Sh:
    def __init__(self, *args, rc='', env=None, term='xterm', cols=80):
        self.home = Path(tempfile.mkdtemp(dir=work))
        (self.home / '.bashrc').write_text(f"PS1='{MARK}'\n" + rc)
        e = {'PATH': os.environ['PATH'], 'HOME': str(self.home), 'TERM': term, 'LC_ALL': 'C.UTF-8', **(env or {})}
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.home)
            if reference:
                os.execvpe('bash', ['bash', *args], e)
            os.execve(binary, [binary, 'bash', *args], e)
        self.pid, self.fd, self.buf = pid, fd, ''
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 24, cols, 0, 0))

    def expect(self, text, timeout=8):
        end = time.time() + timeout
        while time.time() < end:
            if text in self.buf:
                i = self.buf.index(text) + len(text)
                out, self.buf = self.buf[:i], self.buf[i:]
                return out
            if select.select([self.fd], [], [], 0.1)[0]:
                try:
                    d = os.read(self.fd, 4096)
                except OSError:
                    break
                if not d:
                    break
                self.buf += d.decode(errors='replace')
        raise TimeoutError('expected %r, got %r' % (text, self.buf))

    def send(self, data):
        os.write(self.fd, data if isinstance(data, bytes) else data.encode())

    def result(self, keys, timeout=8):
        """Type `keys` and Enter; the output between the markers printed by the command itself."""
        self.expect(MARK)
        self.send(keys)
        self.send('\r')
        self.expect('<<', timeout)
        return self.expect('>>', timeout)[:-2]

    def close(self):
        os.close(self.fd)
        for _ in range(50):
            try:
                if os.waitpid(self.pid, os.WNOHANG)[0]:
                    return
            except ChildProcessError:
                return
            time.sleep(0.02)
        os.kill(self.pid, signal.SIGKILL)
        os.waitpid(self.pid, 0)


# the command prints <<...>>, but what is typed must not contain that
P = "p(){ printf '<%s' '<'; printf '[%s]' \"$@\"; printf '>%s\\n' '>'; }\n"


def keys(name, typed, want, rc='', **kw):
    """One line in a new shell."""
    global count
    count += 1
    sh = Sh('-i', rc=P + rc, **kw)
    try:
        for t in typed[:-1]:
            sh.expect(MARK)
            sh.send(t + '\r')
        got = sh.result(typed[-1])
        if got != want:
            fails.append((name, want, got))
    except (TimeoutError, OSError) as e:
        fails.append((name, want, str(e)[:400]))
    finally:
        sh.close()


def shows(name, typed, want, rc='', after=None, args=('-i',), **kw):
    """`want` appears on the terminal after typing."""
    global count
    count += 1
    sh = Sh(*args, rc=P + rc, **kw)
    try:
        if after is None:
            sh.expect(MARK)
        else:
            sh.expect(after)
        for t in [typed] if isinstance(typed, str) else typed:
            sh.send(t)
            if t is not typed:
                time.sleep(0.4)  # the terminal's mode changes in between
        for w in [want] if isinstance(want, str) else want:
            sh.expect(w)
    except (TimeoutError, OSError) as e:
        fails.append((name, want, str(e)[:400]))
    finally:
        sh.close()


LEFT, RIGHT, UP, DOWN = '\x1b[D', '\x1b[C', '\x1b[A', '\x1b[B'
try:
    # editing
    keys('plain', ['p a b'], '[a][b]')
    keys('left insert', ['p ac' + LEFT + 'b'], '[abc]')
    keys('ctrl-a ctrl-e', ['a b\x01p \x05c'], '[a][bc]')
    keys('backspace', ['p abx\x7fc'], '[abc]')
    keys('utf-8 backspace', ['p あい\x7fう'], '[あう]')
    keys('utf-8 move', ['p あう' + LEFT + 'い'], '[あいう]')
    keys('delete', ['p axb' + LEFT * 2 + '\x1b[3~'], '[ab]')
    keys('ctrl-d deletes', ['p axb' + LEFT * 2 + '\x04'], '[ab]')
    keys('kill word and yank', ['p one two\x17\x19 \x19'], '[one][two][two]')
    keys('kill line', ['garbage\x15p ok'], '[ok]')
    keys('ctrl-k', ['p ok bad' + LEFT * 4 + '\x0b'], '[ok]')
    keys('transpose', ['p ab\x14'], '[ba]')
    keys('alt-b alt-d', ['p one two\x1bb\x1bd3'], '[one][3]')
    keys('alt-u', ['p one\x1bb\x1bu'], '[ONE]')
    keys('home end', ['b\x1b[Hp a\x1b[Fc'], '[abc]')
    keys('ctrl-v', ['p "\x16\t"'], '[\t]')
    keys('paste', ['\x1b[200~p "a\nb"\x1b[201~'], '[a\r\nb]')
    keys('long line', ['p ' + 'x' * 200 + LEFT * 150 + 'y'], '[' + 'x' * 50 + 'y' + 'x' * 150 + ']')
    keys('narrow', ['p ' + 'あ' * 40], '[' + 'あ' * 40 + ']', cols=17)
    keys('continued', ['p "a', 'b"'], '[a\r\nb]', rc=f"PS2='{MARK}'\n")
    shows('ctrl-c', ['garbage\x03', 'p ok\r'], '<<[ok]>>')
    shows('ctrl-c status', ['\x03', 'p $?\r'], '<<[130]>>')
    shows('output before a wait', 'p start; sleep 20\r', '<<[start]>>')
    # history
    keys('up', ['p a', UP], '[a]')
    PGUP, PGDN = '\x1b[5~', '\x1b[6~'
    PAGE = """bind '"\\e[5~": history-search-backward'; bind '"\\e[6~": history-search-forward'\n""" if reference else ''  # as /etc/inputrc
    OLD = [': abc', 'echo x', ': def', 'echo y']
    for name, typed, want in (('', ':' + PGUP, '[:][def]'), (' twice', ':' + PGUP * 2, '[:][abc]'), (' and down', ':' + PGUP * 2 + PGDN, '[:][def]'),
                              (' and back', ':' + PGUP + PGDN, '[:]'), (' no more', ':' + PGUP * 3, '[:][abc]'), (' nothing typed', PGUP * 2, '[:][def]')):
        if not reference or name != ' and back':  # readline does not come back to what was typed
            keys('page up' + name, [*OLD, typed + '\x01p '], want, rc=PAGE)
    if not reference:  # there the cursor stays behind what was typed; here it goes to the end, as with zsh
        keys('page up, then typing', [*OLD, ':' + PGUP * 2 + 'Z\x01p '], '[:][abcZ]', rc=PAGE)
        keys('page up after a change', [': ab', ': ax', ': ac', ':' + PGUP + '\x7fb' + PGUP + '\x01p '], '[:][ab]', rc=PAGE)
    keys('ctrl-r', [': one', ': two', '\x12one\x05; p found'], '[found]')
    keys('!!', [': one', 'p "!!"'], '[: one]')
    keys('!$', [': one two', 'p !$'], '[two]')
    keys('!*', [': one two', 'p !*'], '[one][two]')
    keys('!:1', [': one', ': two', 'p !:1'], '[two]')
    keys('!-2:$', [': one', ': two', 'p !-2:$'], '[one]')
    keys('!?x?:1', [': one', ': two', 'p !?one?:1'], '[one]')
    keys(':h :t :r', [': /a/b.c', 'p !$:h !$:t !$:r'], '[/a][b.c][/a/b]')
    keys(':s', [': one', 'p !$:s/n/N/'], '[oNe]')
    keys('no ! in quotes', ["p '!x' a!"], '[!x][a!]')
    keys('set +H', ['set +H', 'p "a!b"'], '[a!b]')
    keys('^a^b', [': x p', 'true a', '^true^p b^'], '[b][a]')
    shows('missing event', 'p !nosuch\r', '!nosuch: event not found')
    keys('alt-.', [': one two', 'p \x1b.'], '[two]')
    keys('history builtin', [': one', 'p "$(history 2)"'], '[    1  : one\r\n    2  p "$(history 2)"]')
    keys('fc -l', [': one', ': two', 'p "$(fc -ln 1 2)"'], '[\t : one\r\n\t : two]')
    keys('ignorespace', [': one', ' : two', 'p "$(history | wc -l)"'], '[2]', rc='HISTCONTROL=ignoreboth\n')
    keys('ignoredups', [': one', ': one', 'p "$(history | wc -l)"'], '[2]', rc='HISTCONTROL=ignoredups\n')
    keys('HISTIGNORE', [': one', 'ls', 'p "$(history | wc -l)"'], '[2]', rc='HISTIGNORE="ls*:cd"\n')
    keys('cmdhist', ['for i in 1', 'do :', 'done', 'p "$(history 2 | head -1)"'], '[    1  for i in 1; do :; done]', rc=f"PS2='{MARK}'\n")
    # completion
    files = 'touch alpha.txt "with space" beta1 beta2; mkdir -p dir/sub; touch dir/sub/f\n'
    keys('file', ['p al\t'], '[alpha.txt]', rc=files)
    keys('directory', ['p di\ts\tf\t'], '[dir/sub/f]', rc=files)
    keys('blank in a name', ['p wi\t'], '[with space]', rc=files)
    keys('in quotes', ['p "wi\t'], '[with space]', rc=files)
    keys('common part', ['p be\t2'], '[beta2]', rc=files)
    shows('list', 'p be\t\t\t', ['beta1', 'beta2'], rc=files)
    keys('command', ['my_lon\t x'], '[x]', rc='my_long_function(){ p "$@"; }\n')
    keys('variable', ['p $my_va\t'], '[7]', rc='my_variable=7\n')
    keys('after |', ['echo a | my_lon\t'], '[a]', rc='my_long_function(){ read x; p $x; }\n')
    keys('complete -W', ['p fi\t'], '[first]', rc='complete -W "first second" p\n')
    keys('complete -F', ['p x --l\t'], '[x][--long=p]',
         rc='_p(){ COMPREPLY=($(compgen -W "--long=$1 --short" -- "$2")); }; complete -F _p p\n')
    keys('COMP_WORDS', ['p a b\t', 'p "$W"'], '[p a b 2 b a]',
         rc='_p(){ W="${COMP_WORDS[*]} $COMP_CWORD $2 $3"; }; complete -F _p p\n')
    keys('complete -D 124', ['p fi\t'], '[first]', rc='_d(){ complete -W "first" "$1"; return 124; }; complete -D -F _d\n')
    keys('nospace', ['p fi\tx'], '[firstx]', rc='complete -o nospace -W "first second" p\n')
    keys('compopt', ['p fi\tx'], '[firstx]', rc='_p(){ compopt -o nospace; COMPREPLY=(first); }; complete -F _p p\n')
    keys('-o filenames', ['p di\tsu\t'], '[dir/sub/]',
         rc=files + '_p(){ COMPREPLY=($(compgen -f -- "$2")); }; complete -o filenames -F _p p\n')
    keys('option with =', ['p --f=al\t'], '[--f=alpha.txt]', rc=files)
    # prompts
    shows('PS1 escapes', "PS1='\\u:\\w:\\W:\\$:\\j:\\101:$((1+1)) END'\r", f'{os.popen("id -un").read().strip()}:~:~:{"#" if os.getuid() == 0 else "$"}:0:A:2 END')
    shows('PS1 command', "PS1='$(echo in-prompt) $? END'\r", 'in-prompt 0 END')
    shows('PROMPT_COMMAND', '(exit 3)\r', 'st=3', rc="PROMPT_COMMAND='echo st=$?'\n")
    shows('PROMPT_COMMAND array', '\r', ['one', 'two'], rc="PROMPT_COMMAND=('echo one' 'echo two')\n")
    shows('PS0', ': x\r', 'before', rc="PS0='before\\n'\n")
    # startup
    shows('norc', "PS1='A''B> '\r", 'AB> ', args=('--norc',), after='$ ' if os.getuid() else '# ')
    shows('version', 'echo ${BASH_VERSION%%.*}x\r', '5x')
    shows('dumb', 'p a\r', '<<[a]>>', term='dumb')
    shows('noediting', 'p a\r', '<<[a]>>', args=('--noediting', '-i'))
    shows('read -e', 'read -e -p "Q: " x\rabd' + LEFT + 'c\rp $x\r', '<<[abcd]>>')
    shows('read -s', ['read -s x\r', 'secret\rp $x\r'], '<<[secret]>>')
    shows('read -n', 'read -n 2 x; echo; p $x\rab', '<<[ab]>>')
    shows('ctrl-d', '\x04', 'exit')
    shows('job done', 'sleep 0.1 &\rsleep 0.3\r', 'Done')
    shows('ctrl-z', 'sleep 5\r', 'sleep')
    # history file
    count += 1
    sh = Sh('-i', rc=P)
    sh.expect(MARK); sh.send(': kept\r'); sh.expect(MARK); sh.send('exit\r')
    try:
        sh.expect('\0', 3)
    except (TimeoutError, OSError):
        pass
    text = (sh.home / '.bash_history').read_text() if (sh.home / '.bash_history').exists() else None
    if text != ': kept\nexit\n':
        fails.append(('history file', ': kept\nexit\n', text))
    sh.close()
    # the file is longer than the memory, and another shell adds to it
    for name, limits, want in [
        ('history file keeps its lines', 'HISTSIZE=3 HISTFILESIZE=100', ['old%d' % i for i in range(9)] + ['other', ': new', 'exit']),
        ('HISTFILESIZE', 'HISTSIZE=100 HISTFILESIZE=4', ['old8', 'other', ': new', 'exit']),
    ]:
        count += 1
        sh = Sh('-i', rc='for i in {0..8}; do echo old$i; done > ~/.bash_history\n' + limits + '\n')
        try:
            sh.expect(MARK)
            with open(sh.home / '.bash_history', 'a') as f:
                f.write('other\n')
            sh.send(': new\r'); sh.expect(MARK); sh.send('exit\r')
            sh.expect('\0', 2)
        except (TimeoutError, OSError):
            pass
        got = (sh.home / '.bash_history').read_text().split()
        if got != ' '.join(want).split():
            fails.append((name, want, got))
        sh.close()
    # signals while a command runs
    for name, key, want in [('interrupt a command', b'\x03', '130'), ('stop a command', b'\x1a', '148')]:
        count += 1
        sh = Sh('-i', rc=P)
        try:
            sh.expect(MARK); sh.send('sleep 20\r'); time.sleep(0.5); sh.send(key)
            got = sh.result('p $?')
            if got != f'[{want}]':
                fails.append((name, want, got))
        except (TimeoutError, OSError) as e:
            fails.append((name, want, str(e)[:300]))
        finally:
            sh.close()
finally:
    shutil.rmtree(work, ignore_errors=True)

if fails:
    for f in fails:
        print('FAIL', f)
    sys.exit(1)
print(count, 'interactive bash checks passed')
