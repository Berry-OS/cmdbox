"""The functions of zsh 5.9 in src/zfunc, which the shell has itself: they are those of the package, and the
comments left out in the program change nothing.
usage: zsh_functions.py <cmdbox>"""
import os, subprocess, sys, tarfile, tempfile
from pathlib import Path

binary = str(Path(sys.argv[1]).resolve())
root = Path(__file__).resolve().parent.parent
own = sorted((root / 'src/zfunc').iterdir())
fails = []


def zsh(code, cwd, *args):
    r = subprocess.run([binary, 'zsh', '-f', '-c', code, 'zsh', *args], cwd=cwd, capture_output=True, text=True, timeout=30,
                       env={'PATH': os.environ['PATH'], 'HOME': cwd, 'LC_ALL': 'C.UTF-8'})
    return r.stdout + r.stderr


def check(name, got, want):
    if got != want:
        fails.append((name, want[:300], got[:300]))


with tempfile.TemporaryDirectory() as tmp:
    with tarfile.open(root / 'packaging/zsh/functions.tar.xz') as t:
        for f in own:
            check(f.name + ' in the package', f.read_bytes().decode(), t.extractfile('functions/' + f.name).read().decode())
    show = 'fpath=($1); autoload -Uz +X $2 && functions $2'
    for f in own:
        text = zsh(show, tmp, '', f.name)
        # comments within a string or a list stay in what `functions` prints
        lines = zsh(show, tmp, str(root / 'src/zfunc'), f.name).splitlines(True)
        check(f.name, text, ''.join(x for x in lines if not x.lstrip().startswith('#')))
        if len(text) < 40:
            fails.append((f.name, 'a function', text))
    n = 'fpath=(); autoload -Uz '
    check('1+=x', zsh('f() { 2=a; 2+=b; 1+=c; print $1 $2; print -r -- 5+ }; f x', tmp), 'xc ab\n5+\n')
    check('printf %2$s', zsh("printf '%2$s-%1$s.' a b c d; printf '%2$5.1f|' x 2.25", tmp), 'b-a.d-c.  2.2|')
    check('x= 2>/dev/null', zsh('f() { readonly T; T= 2>/dev/null }; f; v=1 > made; print $v; ls', tmp), '')
    for x in 'a1.txt', 'b 2.txt':
        Path(tmp, x).touch()
    check('zmv', zsh(n + "zmv; zmv '(*).txt' '$1.md'; print -l *.md", tmp), 'a1.md\nb 2.md\n')
    check('zmv -W', zsh(n + "zmv; zmv -W '*.md' '*.txt'; print -l *.txt", tmp), 'a1.txt\nb 2.txt\n')
    check('zargs', zsh(n + 'zargs; zargs -n 3 -- 1 2 3 4 -- echo', tmp), '1 2 3\n4\n')
    check('zcalc', zsh(n + "zcalc; zcalc -e '2 ** 10' '7 / 2.'", tmp), '1024\n3.5\n')
    check('zcalc: a function', zsh(n + "zcalc; zcalc -e 'sqrt(16) + 0.5'", tmp), '4.5\n')
    check('regexp-replace', zsh(n + "regexp-replace; v=a1b22; regexp-replace v '[0-9]+' '<$MATCH>'; print $v", tmp), 'a<1>b<22>\n')
    check('catch', zsh(n + 'throw catch; { throw oops } always { catch oops && print caught }', tmp), 'caught\n')
    check('colors', zsh(n + 'colors; colors; print -r -- ${(q+)fg[red]} ${(q+)reset_color}', tmp), "$'\\C-[[31m' $'\\C-[[00m'\n")
    check('relative', zsh(n + 'relative; relative /usr/lib /usr/bin', tmp), '../lib\n')
for f in fails:
    print('FAIL', *map(repr, f))
if fails:
    sys.exit(1)
print(len(own), 'functions of zsh checked')
