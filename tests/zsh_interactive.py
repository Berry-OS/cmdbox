"""Interactive zsh through a pseudo terminal: prompts, hooks, keys, widgets, history, startup files.
usage: zsh_interactive.py <cmdbox> [--real ZSH [MODULES]]   (--real: check the expectations with the real zsh)"""
import fcntl, os, pty, select, shutil, signal, struct, sys, tempfile, termios, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

binary = str(Path(sys.argv[1]).resolve())
real = str(Path(sys.argv[3]).resolve()) if '--real' in sys.argv else None
modules = str(Path(sys.argv[4]).resolve()) if len(sys.argv) > 4 else None
work = Path(tempfile.mkdtemp())
MARK = 'READY> '
UP, DOWN, LEFT, HOME, DEL = '\x1b[A', '\x1b[B', '\x1b[D', '\x1b[H', '\x1b[3~'


class Sh:
    def __init__(self, *args, rc='', files={}, env={}, cols=80):
        self.home = Path(tempfile.mkdtemp(dir=work))
        (self.home / '.zshrc').write_text(f"PS1='{MARK}'\nunsetopt promptsp\n" + rc)
        for name, text in files.items():
            (self.home / name).write_text(text)
        e = {'PATH': os.environ['PATH'], 'HOME': str(self.home), 'TERM': 'xterm', 'LC_ALL': 'C.UTF-8', **env}
        if modules:
            old = files.get('.zshenv', '')
            (self.home / '.zshenv').write_text(f'module_path=({modules}); fpath=({Path(real).parent.parent}/share/zsh/5.9/functions)\n' + old)
            e['LD_LIBRARY_PATH'] = str(Path(modules).parent.parent)
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.home)
            if real:
                os.execve(real, args if args and args[0] == '-zsh' else ['zsh', *args], e)
            os.execve(binary, ['-zsh', *args[1:]] if args and args[0] == '-zsh' else [binary, 'zsh', *args], e)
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
        raise TimeoutError('expected %r, got %r' % (text, self.buf[-600:]))

    def send(self, data):
        os.write(self.fd, data if isinstance(data, bytes) else data.encode())

    def close(self):
        os.close(self.fd)
        for _ in range(100):
            if os.waitpid(self.pid, os.WNOHANG)[0]:
                return
            time.sleep(0.02)
        os.kill(self.pid, signal.SIGKILL)
        os.waitpid(self.pid, 0)


# p prints <<...>>, but what is typed must not contain that
P = "p() { printf '<%s' '<'; printf '[%s]' \"$@\"; printf '>%s\\n' '>'; }\n"
tests = []


def keys(name, typed, want, rc='', **kw):
    """The last line prints <<want>>."""
    def go():
        sh = Sh(*kw.pop('args', ()), rc=P + rc, **kw)
        try:
            for t in typed:
                sh.expect(MARK)
                time.sleep(0.05)
                for part in t if isinstance(t, tuple) else (t,):
                    sh.send(part)
                    time.sleep(0.05)
                sh.send('\r')
            sh.expect('<<')
            got = sh.expect('>>')[:-2]
            return None if got == want else (name, want, got)
        except (TimeoutError, OSError) as e:
            return name, want, str(e)[:900]
        finally:
            sh.close()
    tests.append(go)


def shows(name, typed, want, rc='', after=MARK, **kw):
    """These texts appear on the terminal one after the other."""
    def go():
        sh = Sh(*kw.pop('args', ()), rc=P + rc, **kw)
        try:
            sh.expect(after)
            for t in typed if isinstance(typed, list) else [typed]:
                time.sleep(0.15)
                sh.send(t)
            for w in want if isinstance(want, list) else [want]:
                sh.expect(w)
        except (TimeoutError, OSError) as e:
            return name, want, str(e)[:900]
        finally:
            sh.close()
    tests.append(go)


# editing
keys('plain', ['p a b'], '[a][b]')
keys('insert in the middle', [('p ac', LEFT, 'b')], '[abc]')
keys('home', [(' x', '\x01', 'p')], '[x]')
keys('ctrl-k ctrl-y', [('p a b', LEFT, LEFT, '\x0b', '\x15', '\x19', ' y')], '[a][b][y]')
keys('ctrl-u takes the whole line', [('junk junk', LEFT, LEFT, '\x15', 'p k')], '[k]')
keys('ctrl-w', [('p one two', '\x17', '3')], '[one][3]')
keys('ctrl-d deletes', [('p abc', LEFT, LEFT, '\x04')], '[ac]')
keys('undo with ctrl-_', [('p abc', '\x17', '\x1f')], '[abc]')
keys('ctrl-c gives up the line', [('p no\x03',), 'p yes'], '[yes]')
keys('several lines', ['for i in 1 2; do\r p $i\rdone >/dev/null; p z'], '[z]')
keys('japanese', [('p 日本語', LEFT, '\x7f')], '[日語]')
# history
keys('up', ['true one', 'true two', (UP, UP, '\x01', 'p ')], '[true][one]')
keys('up and down', ['true one', 'true two', (UP, UP, DOWN, '\x01', 'p ')], '[true][two]')
keys('!!', ['true one', 'p !!'], '[true][one]')
keys('!$', ['true one two', 'p !$'], '[two]')
keys('^r', ['true alpha', 'true beta', ('\x12', 'alp', '\x01', 'p ')], '[true][alpha]')
keys('hist_ignore_dups', ['true', 'true', 'true', 'fc -l 1 > f', 'p $(wc -l < f)'], '[1]', rc='HISTSIZE=100; setopt histignoredups\n')
keys('hist_ignore_space', [' true a', 'true b', 'fc -ln 1 > f', 'read -r x < f; p $x'], '[true b]', rc='HISTSIZE=100; setopt histignorespace\n')
keys('up-line-or-search', ['true abc', 'echo x', ('tr', '\x1bOA', '\x01', 'p ')], '[true][abc]', rc="bindkey '^[OA' up-line-or-beginning-search\nautoload -U up-line-or-beginning-search; zle -N up-line-or-beginning-search\n")
keys('history-beginning-search', ['true abc', 'echo x', ('true', '\x10', '\x01', 'p ')], '[true][abc]', rc="bindkey '^P' history-beginning-search-backward\n")
# keys and widgets
keys('bindkey -s', [('\x0f',)], '[macro]', rc="bindkey -s '^O' 'p macro'\n")
keys('widget with BUFFER', [('abc', '\x18\x18')], '[abc]', rc="w() { BUFFER=\"p $BUFFER\"; CURSOR=$#BUFFER }\nzle -N w\nbindkey '^X^X' w\n")
keys('widget with LBUFFER', [('p ac', LEFT, '\x0f')], '[abc]', rc="w() { LBUFFER+=b }\nzle -N w\nbindkey '^O' w\n")
keys('widget calls others', [('x', '\x0f')], '[x]', rc="w() { zle beginning-of-line; zle -U ''; LBUFFER+='p ' }\nzle -N w\nbindkey '^O' w\n")
keys('accept-line in a widget', [('p q', '\x0f')], '[q]', rc="w() { zle accept-line }\nzle -N w\nbindkey '^O' w\n")
keys('bindkey to a command', [('p abc', '\x0f', 'z')], '[z]', rc="bindkey '^O' backward-kill-word\n")
# prompts
shows('percent codes', '', ['~ %# ' if os.getuid() == 0 else '~ %% '], rc="PS1='%~ %%%# '\n", after='')
shows('colors', '', ['\x1b[31mred\x1b[39m$ '], rc="PS1='%F{red}red%f$ '\n", after='')
shows('right prompt', '', ['left> ', 'RIGHT'], rc="PS1='left> '; RPROMPT='RIGHT'\n", after='')
shows('prompt_subst and precmd', ['true\r'], ['n1 ', 'n2 '], rc="setopt promptsubst; precmd() { ((n++)) }; PS1='n$n '\n", after='')
shows('status in the prompt', ['false\r'], ['0% ', '1% '], rc="PS1='%?%% '\n", after='')
shows('second prompt', ['if true\r'], ['if> '])
shows('second prompt of a quote', ['echo "a\r'], ['dquote> '])
shows('chpwd', ['cd /\r'], ['went /\r\n'], rc='chpwd() { echo went $PWD }\n')
shows('preexec', ['echo hi\r'], ['[echo hi]', 'hi\r\n'], rc='preexec() { echo "[$1]" }\n')
shows('hooks by add-zsh-hook', ['true\r'], ['A', 'B', MARK], rc='autoload -Uz add-zsh-hook; a() { echo A }; b() { echo B }; add-zsh-hook precmd a; add-zsh-hook precmd b\n', after='')
shows('unfinished output', ['printf abc\r'], ['abc', '\x1b[7m', MARK], rc='setopt promptsp\n')
shows('vcs_info', ['git init -q r; cd r; git symbolic-ref HEAD refs/heads/topic; PS1="now> "\r', 'true\r'], ['now> ', '(git)-[topic]-'], rc="autoload -Uz vcs_info; precmd() { vcs_info; print -r -- $vcs_info_msg_0_ }\n")
shows('prompt of a function', ['f() {\r'], ['function> '])
shows('prompt of nested parts', ['for i in 1; do if true; then\r'], ['for then> '])
shows('prompt of a pipe', ['true |\r'], ['pipe> '])
shows('prompt of &&', ['true &&\r'], ['cmdand> '])
shows('prompt of a subshell', ['( true\r'], ['subsh> '])
shows('prompt of case', ['case x in\r'], ['case> '])
shows('prompt of $(', ['echo $(true\r'], ['cmdsubst> '])
shows('prompt of a heredoc', ['cat <<E\r'], ['heredoc> '])
shows('jobs', ['sleep 5 & sleep 6 &\r', 'jobs\r', 'kill %1 %2\r'], ['[1]  - running    sleep 5', '[2]  + running    sleep 6', 'terminated  sleep'])
# shell behaviour
shows('autocd', ['/usr\r', 'pwd\r'], ['pwd', '/usr\r\n'], rc='setopt autocd\n')
shows('a comment is an error by default', ['echo a # b\r'], ['a # b\r\n'])
shows('ctrl-d ends', ['\x04'], ['bye'], files={'.zlogout': ''}, rc='zshexit() { echo bye }\n')
shows('not found', ['nosuchcmd\r'], ['zsh: command not found: nosuchcmd'])
shows('background job', ['sleep 0.3 &\r'], ['[1] ', 'done       sleep 0.3'], rc='setopt notify\n')
shows('stopped job', ['sleep 9\r', '\x1a', 'fg\r', '\x03', 'p $?\r'], ['suspended  sleep 9', 'continued  sleep 9', '[130]'])
shows('completion of a file', ['cat uniq\t'], ['uniqname'], files={'uniqname': ''})
shows('completion of a command', ['typeset -f uniqfunc_x >/dev/null; uniqf\t'], ['uniqfunc_x '], rc='uniqfunc_x() { : }\n')
shows('vared', ['v=old; vared v; p $v\r', 'er\r'], ['[older]'])
shows('read -q', ['read -q "?ok? " && p yes\r', 'y'], ['ok? ', '[yes]'])
# startup files
F = {'.zshenv': 'echo env\n', '.zprofile': 'echo profile\n', '.zlogin': 'echo login\n', '.zlogout': 'echo logout\n'}
shows('login shell', ['exit\r'], ['env', 'profile', 'login', MARK, 'logout'], files=F, args=('-zsh',), after='')
shows('no login shell', [], ['env', MARK], files=F, after='')


def history_file():
    sh = Sh(rc='HISTFILE=~/.hist; HISTSIZE=50; SAVEHIST=50; setopt extendedhistory\n', files={'.hist': ': 5:0;true old\n'})
    try:
        for t in ('true new', 'true 日本', 'exit'):
            sh.expect(MARK)
            time.sleep(0.05)
            sh.send(t + '\r')
        for _ in range(60):
            text = (sh.home / '.hist').read_bytes()
            if b'exit' in text:
                break
            time.sleep(0.05)
        want = [b'true old', b'true new', '日本'.encode(), b'exit']
        lines = text.split(b'\n')[:-1]
        # bytes 0x83-0xa2 are written as 0x83 and the byte ^ 32
        plain, i = b'', 0
        while i < len(text):
            if text[i] == 0x83:
                i += 1
                plain += bytes([text[i] ^ 32])
            else:
                plain += text[i:i + 1]
            i += 1
        ok = len(lines) == 4 and all(w in x for w, x in zip(want, plain.split(b'\n'))) and all(x.startswith(b': ') for x in lines)
        return None if ok else ('history file', want, text)
    except (TimeoutError, OSError) as e:
        return 'history file', '', str(e)[:400]
    finally:
        sh.close()


tests.append(history_file)
try:
    with ThreadPoolExecutor(4) as pool:
        fails = [f for f in pool.map(lambda t: t(), tests) if f]
finally:
    shutil.rmtree(work, ignore_errors=True)
for f in fails:
    print('FAIL', *map(repr, f))
if fails:
    sys.exit(1)
print(len(tests), 'interactive zsh checks passed')
