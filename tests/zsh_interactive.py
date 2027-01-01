"""Interactive zsh through a pseudo terminal: prompts, hooks, keys, widgets, history, startup files.
usage: zsh_interactive.py <cmdbox> [--real ZSH [MODULES]]   (--real: check the expectations with the real zsh)"""
import fcntl, os, pty, select, shutil, signal, struct, sys, tarfile, tempfile, termios, time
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
            (self.home / name).parent.mkdir(exist_ok=True)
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


# the functions of zsh 5.9, as the package installs them
FUNCTIONS = None
for f in (Path(__file__).parent.parent / 'packaging/zsh/functions.tar.xz',):
    if f.exists():
        with tarfile.open(f) as t:
            t.extractall(work, filter='data')
        FUNCTIONS = f'{work}/functions'
FPATH = f'fpath=({FUNCTIONS})\n' if FUNCTIONS else ''
ESC = '\x1b'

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
PGUP, PGDN = ESC + '[5~', ESC + '[6~'
OLD = ['true abc', 'echo x', 'true def', 'echo y']
# history-search-end from the shell itself, without the directory of functions
END = ("fpath=(); autoload -Uz history-search-end\nfor i in back for; do zle -N history-beginning-search-${i}ward-end history-search-end; done\n"
       "bindkey '^[[5~' history-beginning-search-backward-end '^[[6~' history-beginning-search-forward-end\n")
for what, rc in [('history-search-end', END)] + ([] if real else [('page up', ''), ('page up in vi mode', 'bindkey -v\n')]):
    if real:
        rc = rc.replace('fpath=(); ', '')
    P0 = "bindkey '^A' beginning-of-line\n" + rc if 'vi' not in what else rc + "bindkey '^A' beginning-of-line\n"
    keys(what, [*OLD, ('tr', PGUP, '\x01', 'p ')], '[true][def]', rc=P0)
    keys(what + ': twice, cursor at the end', [*OLD, ('tr', PGUP, PGUP, 'Z', '\x01', 'p ')], '[true][abcZ]', rc=P0)
    keys(what + ': and down', [*OLD, ('tr', PGUP, PGUP, PGDN, '\x01', 'p ')], '[true][def]', rc=P0)
    keys(what + ': back to what was typed', [*OLD, ('tr', PGUP, PGDN, '\x01', 'p ')], '[tr]', rc=P0)
    keys(what + ': no more', [*OLD, ('tr', PGUP, PGUP, PGUP, '\x01', 'p ')], '[true][abc]', rc=P0)
    keys(what + ': nothing typed', [*OLD, (PGUP, PGUP, '\x01', 'p ')], '[true][def]', rc=P0)
if not real:
    for a, b in ((ESC + '[H', ESC + '[F'), (ESC + 'OH', ESC + 'OF'), (ESC + '[1~', ESC + '[4~')):
        keys('home and end ' + a[1:], [(' ab', a, 'p', b, 'c')], '[abc]')
        keys('home and end in vi mode ' + a[1:], [(' ab', a, 'p', b, 'c')], '[abc]', rc='bindkey -v\n')
        keys('home and end in vi command mode ' + a[1:], [('xp ab', ESC, a, 'x', b, 'ac')], '[abc]', rc='bindkey -v; KEYTIMEOUT=1\n')
    keys('delete', [('p abc', LEFT, LEFT, DEL)], '[ac]')
    keys('delete in vi mode', [('p abc', LEFT, LEFT, DEL)], '[ac]', rc='bindkey -v\n')
    keys('page up: a binding of the user', [('p a', PGUP)], '[ab]', rc="w() { LBUFFER+=b }\nzle -N w\nbindkey '^[[5~' w\n")
    # functions of zsh that the shell has itself
    N = 'fpath=()\n'
    keys('own select-word-style', [('p a/b/c', '\x17', 'd')], '[a/b/d]', rc=N + 'autoload -Uz select-word-style; select-word-style bash\n')
    keys('own edit-command-line', [('x', '\x0f')], '[edited]', rc=N + "autoload -Uz edit-command-line; zle -N edit-command-line; bindkey '^O' edit-command-line\ned() { echo p edited > $1 }; EDITOR=ed\n")
    keys('own bracketed-paste-magic', [('p http://x/?a\\&b', '\x1b[200~=1\x1b[201~')], '[http://x/?a&b=1]', rc=N + 'setopt nonomatch; autoload -Uz bracketed-paste-magic url-quote-magic; zle -N bracketed-paste bracketed-paste-magic; zle -N self-insert url-quote-magic\n')
    keys('own url-quote-magic', ['true', ('p http://x/?a&b',)], '[http://x/?a&b]', rc=N + 'setopt nonomatch; autoload -Uz url-quote-magic; zle -N self-insert url-quote-magic\n')
    keys('own surround', [('p "a b"', ESC, 'h', "cs\"'", 'A c')], '[a b][c]', rc='bindkey -v; KEYTIMEOUT=1\n' + N + 'autoload -Uz surround; zle -N change-surround surround; bindkey -a cs change-surround\n')
    keys('own select-quoted', [('p "a b"', ESC, 'h', 'ci"', 'z')], '[z]', rc='bindkey -v; KEYTIMEOUT=1\n' + N + "autoload -Uz select-quoted; zle -N select-quoted; bindkey -M viopp 'i\"' select-quoted\n")
    keys('own smart-insert-last-word', ['true word 1', ('p ', '\x0f')], '[word]', rc=N + "autoload -Uz smart-insert-last-word; zle -N smart-insert-last-word; bindkey '^O' smart-insert-last-word\n")
    keys('own cdr', ['cd /usr; cd /tmp; cd /', 'cdr 2; p $PWD'], '[/usr]', rc=N + "autoload -Uz chpwd_recent_dirs cdr add-zsh-hook; add-zsh-hook chpwd chpwd_recent_dirs; zstyle ':chpwd:*' recent-dirs-file $HOME/recent\n")
keys('MARK stays with the history', ['true abc', ('p x', '\x0f', UP, '\x18\x18')], '[3]', rc="m() { MARK=CURSOR }; w() { BUFFER=\"p $MARK\" }\nzle -N m; zle -N w\nbindkey '^O' m '^X^X' w\n")
keys('local MARK and CURSOR', [('p abc', LEFT, '\x0f')], '[abc][0][4]', rc="g() { MARK=1 CURSOR=2 }; f() { local MARK=$MARK CURSOR=$CURSOR; g; CURSOR=MARK; BUFFER[CURSOR+2]='' }\nw() { f; BUFFER=\"p abc $MARK $CURSOR\" }\nzle -N w\nbindkey '^O' w\n")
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
# vi mode
VI = 'bindkey -v; KEYTIMEOUT=1\n'
keys('vi: change words', [('p one two', ESC, 'b', 'cwthree', ESC, '0', 'w', 'x')], '[ne][three]', rc=VI)
keys('vi: delete, put, repeat', [('p a b c', ESC, 'x', 'p', '.', 'u')], '[a][b][c]', rc=VI)
keys('vi: text objects', [('p one two three', ESC, 'b', 'h', 'diw', 'i', 'x', ESC, 'w', 'daw')], '[one]', rc=VI)
keys('vi: counts and registers', [('p a b c d', ESC, '"q2db', '"qp')], '[a][db][c]', rc=VI)
keys('vi: visual mode', [('p abcdef', ESC, 'hvhd')], '[abcf]', rc=VI)
keys('vi: history', ['true one', 'true x', (ESC, 'kk', '0cwp', ESC)], '[one]', rc=VI)
keys('vi: surround', [('p "a b"', ESC, 'h', "cs\"'", 'A c')], '[a b][c]', rc=VI + 'autoload -Uz surround; zle -N change-surround surround; bindkey -a cs change-surround\n')
# what widgets see and show
keys('KEYMAP, WIDGET and NUMERIC', [('\x1b3', '\x0f')], '[w][main][3]', rc="w() { BUFFER=\"p $WIDGET $KEYMAP $NUMERIC\"; CURSOR=$#BUFFER }\nzle -N w\nbindkey '^O' w\n")
keys('zle -F', ['p "$(<got)"'], '[ping]', rc='exec {fd}<> <(:); echo ping > q; exec {fd}< q; h() { read -u $1 l; echo $l > got; zle -F $1 }\nzle -F $fd h; precmd() { sleep 0.1 }\n')
keys('fc -p', ['true x', 'fc -p', 'true y', 'fc -ln 1 > a', 'fc -P', 'fc -ln 1 > b', 'p $(<a) - $(<b)'], '[true][y][-][true][x][fc][-p]', rc='HISTSIZE=100\n')
keys('undo in a widget', [('p a', '\x0f')], '[a]', rc="w() { local n=$UNDO_CHANGE_NO; BUFFER+=xx; zle undo $n }\nzle -N w\nbindkey '^O' w\n")
keys('bracketed-paste-magic', [('p http://x/?a\\&b', '\x1b[200~=1\x1b[201~')], '[http://x/?a&b=1]', rc='setopt nonomatch; autoload -Uz bracketed-paste-magic url-quote-magic; zle -N bracketed-paste bracketed-paste-magic; zle -N self-insert url-quote-magic\n' + FPATH)
shows('region_highlight', ['l'], ['\x1b[31ml'], rc="hl() { region_highlight=('0 2 fg=red') }\nautoload -Uz add-zle-hook-widget; zle -N zle-line-pre-redraw hl\n" + FPATH)
shows('POSTDISPLAY', ['ec'], ['ho hello'], rc="pd() { [[ $BUFFER = ec ]] && POSTDISPLAY='ho hello' }\nzle -N zle-line-pre-redraw pd\n")
shows('zle -M', ['\x0f'], ['note here'], rc="w() { zle -M 'note here' }\nzle -N w\nbindkey '^O' w\n")
# the completion functions of zsh
if FUNCTIONS:
    C = FPATH + 'autoload -Uz compinit; compinit -D -u\n'
    D = {'alpha.txt': '', 'beta file': '', 'sub/inner': ''}
    keys('compinit: a file', [('p al', '\t')], '[alpha.txt]', rc=C, files=D)
    keys('compinit: quoting', [('p be', '\t')], '[beta file]', rc=C, files=D)
    keys('compinit: the middle of a path', [('p s/i', '\t')], '[sub/inner]', rc=C, files=D)
    shows('compinit: descriptions', ['tar --excl', '\t'], ['exclude'], rc=C)
    keys('compinit: a parameter', ['uniq_var=5', ('p $uniq_v', '\t')], '[5]', rc=C)
    shows('compinit: a list', ['p ', '\t'], ['alpha.txt'], rc=C, files=D)
    keys('compinit: menu selection', [('p ', '\t', '\t', '\x1b[C', '\r')], '[beta file]', rc=C + "zstyle ':completion:*' menu select\n", files=D)
    keys('compinit: ignoring case', [('p AL', '\t')], '[alpha.txt]', rc=C + "zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}'\n", files=D)
    keys('compinit: correction', [('p alhpa.txt', '\t')], '[alpha.txt]', rc=C + "zstyle ':completion:*' completer _complete _approximate\n", files=D)
    keys('compinit: compdef', [('uniqcmd th', '\t')], '[three]', rc=C + "uniqcmd() { p $@ }; _u() { compadd one two three }; compdef _u uniqcmd\n")
    keys('compinit: _arguments', [('uniqcmd --na', '\t', 'x')], '[--name=x]', rc=C + "uniqcmd() { p $@ }; _u() { _arguments '--name=-[a name]:name:' '--other' }; compdef _u uniqcmd\n")
    keys('compinit: bash completions', [('uniqcmd fo', '\t')], '[foobar]', rc=C + "autoload -Uz bashcompinit; bashcompinit; uniqcmd() { p $@ }; _u() { COMPREPLY=($(compgen -W 'foobar other' -- $2)) }; complete -F _u uniqcmd\n")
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
