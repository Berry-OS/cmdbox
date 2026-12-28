#!/usr/bin/env python3
"""cmdbox rg must behave like ripgrep: output, order and exit status.

usage: rg_compat.py <cmdbox> [<ripgrep> [random-cases [seed]]]
Without a real ripgrep (14.x) only the built-in expectations are checked.
"""
import concurrent.futures
import gzip
import bz2
import lzma
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile

box = os.path.abspath(sys.argv[1])
jobs = os.environ.get('JOBS')  # give every search this many processes
ref = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else None
count = int(sys.argv[3]) if len(sys.argv) > 3 else 1500
seed = int(sys.argv[4]) if len(sys.argv) > 4 else 1
skip = os.environ.get("SKIP", "").split()  # options to leave out of the random cases
work = tempfile.mkdtemp(prefix='rgcmp')
home = work + '/home'
root = work + '/t'
env = dict(os.environ, HOME=home, LC_ALL='C.UTF-8', TERM='xterm')
for name in ('XDG_CONFIG_HOME', 'RIPGREP_CONFIG_PATH', 'NO_COLOR'):
    env.pop(name, None)


def w(name, data=b'foo\n'):
    path = os.path.join(root, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'wb') as f:
        f.write(data if isinstance(data, bytes) else data.encode())


# ------------------------------------------------------------ the files
w('a.txt', 'foo bar\nx\ny\nz\nfoo foo\nend')
w('b.bin', b'foo\0bar\nfoo\n')
w('c.bin', b'hello\nfoo\n\0\n')
w('n.txt', 'no nl foo')
w('sub/d.c')
w('.hid/e')
w('empty', '')
w('crlf.txt', 'foo\r\nbar foo\r\n\r\nbaz\r\n')
w('jp.txt', '日本語 日本\nテスト foo ÀÉ àé\nΣσς ſ K k\n')
w('latin.txt', b'caf\xe9 foo\nfoo \xff\xfe bar\n')
w('bom.txt', b'\xef\xbb\xbffoo bom\n')
w('u16.txt', 'foo 日本 utf-16\nsecond\n'.encode('utf-16'))
w('sjis.txt', '日本語 foo\nカタカナ\n'.encode('cp932'))
w('euc.txt', '日本語 foo\n'.encode('euc-jp'))
w('ctx.txt', ''.join('%s %d\n' % ('foo' if i in (4, 5, 9, 16, 40) else 'line', i) for i in range(1, 50)))
w('long.txt', 'short foo\n' + 'x' * 60 + ' foo ' + 'y' * 60 + ' foo\n\tfoo\n   foo foo\n')
w('caps.txt', 'fooabc x1 12ab\nkey=value; k2=v2\n--dash\n$100 {a} [b]\n')
w('big.txt', ''.join('line %d %s\n' % (i, 'needle' if i % 9973 == 7 else 'hay') for i in range(60000)))
w('late.bin', b'foo first\n' + b'abcdefg\n' * 40000 + b'foo\0\nfoo\n')
w('nul.dat', b'a\0b\nc\0foo\0')
w('comp/a.gz', gzip.compress(b'foo in gz\n'))
w('comp/a.bz2', bz2.compress(b'foo in bz2\n'))
w('comp/a.xz', lzma.compress(b'foo in xz\n'))
w('comp/a.lzma', lzma.compress(b'foo in lzma\n', lzma.FORMAT_ALONE))
w('pats', 'foo\nbar\n')
w('none', '')
# a repository with rules
for f in ('a/b/k.log', 'a/k.txt', 'a/b/z.txt', 'node_modules/x/y.txt', 'keep.log', 'sub/in.log', 'sub/in.txt', '.hid.txt', 'x.c', 'x.h',
          'Makefile', 'sp ace.txt', '{q}.txt', 'build/o.o', 'src/build/p.c', 'src/deep/er/q.py', 'src/deep/r.py', 'tmp1', 'tmpA', 'docs/a.md',
          'docs/b/a.md', 'g/x.gen', '#hash', '!bang', 'tr ', 'w.min.js', 'w.js', 'UP.TXT', 'sub/keep/x.log', 'only/dot', 'only/rg', 'nested/n.txt'):
    w('repo/' + f)
os.makedirs(root + '/repo/.git/info')
os.makedirs(root + '/repo/nested/.git')
w('repo/.gitignore', '*.log\n!keep.log\nnode_modules/\n/a/b/z.txt\n/build\ntmp[0-9]\n# comment\n\\#hash\n\\!bang\ndocs/**/a.md\n*.{gen,min.js}\nn.txt\n')
w('repo/.git/info/exclude', 'x.c\n')
w('repo/.ignore', '!.hid.txt\nonly/dot\n')
w('repo/.rgignore', 'only/rg\n!only/dot\n')
w('repo/src/.gitignore', 'deep/*\n!deep/r.py\n')
w('repo/sub/.gitignore', '!in.log\n')
w('plain/.gitignore', '*.txt\n')
w('plain/a.txt')
w('plain/a.md')
w('rules', '*.md\n')
os.symlink('a', root + '/repo/lnk')
os.symlink('..', root + '/repo/a/loop')
os.symlink('nada', root + '/broken')
os.makedirs(home + '/.config/git')
with open(home + '/.config/git/ignore', 'w') as f:
    f.write('*.h\n')

cases = []  # (arguments, directory, standard input)


def c(line, cwd='', stdin=None):
    cases.append((line if isinstance(line, list) else line.split(), cwd, stdin))


ALL = 'a.txt n.txt sub --sort path'
for line in ('foo', 'foo ./', 'foo .', 'foo . -uu', 'foo . -uuu', 'foo b.bin', 'foo c.bin', '-c foo b.bin', 'foo b.bin -a', 'foo late.bin',
             '-c foo', '-l foo', '-c foo late.bin', '-l foo late.bin', '--count-matches foo', '--files-without-match foo', '--files', '--files -.', '-c foo --include-zero',
             '-l0 foo', '-c0 foo', '-H foo a.txt', '-I foo', '-0 foo', '-q foo', '-q nothing', 'nothing', 'needle big.txt -n', '-c hay big.txt',
             '-b needle big.txt', '-C2 needle big.txt', '-v hay big.txt', '--binary foo', '--binary -c foo',
             '--color always -n foo ' + ALL, '--color always --heading -n --column foo ' + ALL, '--heading foo ' + ALL, '--vimgrep foo ' + ALL,
             '-p foo ' + ALL, '-p -C1 foo ' + ALL, '-A1 -n foo ' + ALL, '-B1 -n foo ' + ALL, '-C1 -n bar ' + ALL, '-C1 --heading foo ' + ALL,
             '-A1 --no-context-separator foo ' + ALL, '-A1 --context-separator XX foo ' + ALL, '-A1 --context-separator \\t\\x41 foo ' + ALL,
             '-C1 --field-match-separator @ --field-context-separator # -n foo ' + ALL, '-C1 -b --column -n foo ctx.txt', '-A3 -B1 foo ctx.txt -n',
             '-A100 foo ctx.txt -n', '-B100 foo ctx.txt -n', '-A2 -v line ctx.txt -n', '-C3 -A0 foo ctx.txt -n', '--passthru -n foo a.txt',
             '--passthru foo ' + ALL, '-m1 -A5 -n foo|x a.txt', '-m2 -C2 foo ctx.txt -n', '-m1 foo ' + ALL, '-m0 foo a.txt', '-m1 -v foo a.txt',
             '-m1 -c foo ctx.txt', '--stop-on-nonmatch foo ctx.txt', '--stop-on-nonmatch foo a.txt', '-o -b foo a.txt', '-o -n --column foo a.txt',
             '-r X foo a.txt', '-o -r X foo a.txt -n --column', '--vimgrep -r ZZZZ oo a.txt', '--column -r ZZ oo a.txt', '-r X -v foo a.txt',
             '-v -o foo a.txt', '-v -n --column foo a.txt', '-v --count-matches foo a.txt', '-v --vimgrep foo a.txt', '-v -c foo a.txt',
             '-M5 -n --column foo a.txt', '-M5 -o foo.* a.txt', '-M5 -A1 x|z a.txt', '-M5 --vimgrep foo a.txt', '-M20 foo long.txt',
             '-M20 --max-columns-preview foo long.txt', '-M7 foo a.txt', '-M6 foo a.txt', '-M8 foo a.txt', '-M70 --max-columns-preview --color always foo long.txt', '-M3 --max-columns-preview 日 jp.txt',
             '--trim -n foo long.txt', '--trim --column foo long.txt', '--trim --color always foo long.txt', '--trim -o foo long.txt',
             '--trim -C1 foo long.txt', '-f pats a.txt', '-f none a.txt', '-c -f pats -e x a.txt', '-e foo -e bar a.txt -o',
             '-w foo caps.txt', '-w foo a.txt -o', '-x foo sub/d.c', '-x fo sub/d.c', '-xF foo sub/d.c', '-F $100 caps.txt', '-F -e --dash caps.txt', '-e --dash caps.txt', '-- --dash caps.txt',
             '-F {a} caps.txt', '-wF 日本 jp.txt', '-i -F À jp.txt -o', '-i σ jp.txt -o', '-i k jp.txt -o', '-i s jp.txt -o', '-S foo', '-S Foo', '-iF FOO a.txt',
             '--crlf foo$ crlf.txt', 'foo$ crlf.txt', '--crlf -o foo.* crlf.txt', '--crlf --color always foo.* crlf.txt', '--crlf -v foo crlf.txt', '--crlf ^$ crlf.txt -n', '--crlf -x foo crlf.txt', '--crlf -r X foo crlf.txt',
             '--null-data -n b nul.dat', '--null-data foo nul.dat', '--null-data -o . nul.dat',
             'foo latin.txt', 'caf.? latin.txt -o', '--json foo latin.txt', '--json foo a.txt', '--json foo ' + ALL, '--json -C1 bar a.txt', '--json nothing a.txt', '--json -U z\\nfoo a.txt', '--json -r X foo a.txt',
             '--json -v foo a.txt', '--json -m1 foo a.txt', '--stats foo ' + ALL, '--stats -c foo ' + ALL, '--stats -q foo ' + ALL, '--stats -v foo a.txt',
             '^foo bom.txt', 'foo u16.txt', '日 u16.txt -o', 'foo sjis.txt', '-E sjis 日本 sjis.txt', '-E shift_jis カ+ sjis.txt -o', '-E euc-jp 語 euc.txt', '-E none foo u16.txt', '-E utf-16le foo u16.txt',
             '-z foo comp', 'foo comp', '--pre cat foo a.txt', '--pre cat --pre-glob *.zz foo a.txt',
             '-U z\\nfoo|end -n --column a.txt', '-U -o z\\nfoo -n --column a.txt', '-U -r Q z\\nfoo -n a.txt', '-U --color always -n z\\nfoo a.txt',
             '-U -c y\\nz\\n a.txt', '-U --count-matches o a.txt', '-U --vimgrep z\\nfoo a.txt', '-U -v x\\ny -n a.txt', '-U y\\nz\\n a.txt -n -C1', '-U (?s)x.*f a.txt', '-U --multiline-dotall x.*f a.txt -n', '-U -o -b y\\nz a.txt', '-U [^a]+ a.txt', '-U \\s a.txt -c', '-U x$ a.txt -n', '-U ^f a.txt -n', '-U \\Af a.txt -n', '-U d\\z a.txt -n', '-U foo ' + ALL,
             '-tc foo', '-Tc foo', '-tzz foo', '-ttxt -Tc foo', '--type-add zz:*.bin -tzz --binary foo', '--type-add q:include:c,txt -tq foo', '--type-clear txt -ttxt foo', '--type-list',
             'foo nope', 'foo nope a.txt', 'foo -g *.zzz', 'foo --max-depth 0', 'foo --max-depth 1', '--max-filesize 10 foo', '--max-filesize 1K foo', '-g !*.txt foo', '-g *.txt -g !a.* foo',
             '--zork x', '-A', '-A x foo', '--color zz foo', '--sort zz foo', '-g [a foo', '-g {a foo', '--max-filesize 3Q x', '--colors zz foo', '--type-add zz foo', '--no-heading=3 foo',
             '( a.txt', 'a\\nb a.txt', '--sortr path foo', '--sortr path --files', '-L foo --files', 'foo broken',
             '--colors match:fg:blue --colors match:style:underline --colors path:none --color always foo ' + ALL, '--colors match:none --color always foo a.txt', '--colors line:bg:3 --colors match:bg:1,0xff,3 --colors match:style:nobold --color always -n foo a.txt',
             '--colors match:style:intense --color always foo a.txt', '--colors path:fg:red --colors path:style:bold --color always foo ' + ALL, '--path-separator # -l foo ' + ALL):
    args = line.split()
    if '--sort' not in args and '--sortr' not in args:
        args = ['--sort', 'path'] + args
    c(args)
for line in ('--files', '--files -.', '--files -g *.txt', '--files -g !*.txt', '--files -g a', '--files -g /a/**', '--files -g a/', '--files -g !a/', '--files -g !a', '--files -tc', '--files -Tc -g *.h',
             '--files --no-ignore', '--files --no-ignore-vcs', '--files --no-ignore-dot', '--files --no-ignore-exclude', '--files --no-ignore-global', '--files --no-ignore-files --ignore-file ../rules',
             '--files -u', '--files -uu', '--files a/b/k.log', '--files -g *.txt x.h', '--files --max-depth 1', '--files --max-depth 2', '--files -d3', '--files -tall', '--files -L', '--files --iglob *.TXT', '--files -g *.TXT --glob-case-insensitive',
             '--files -g *.{c,h}', '--files -g {a,src}/**', '--files -g **/deep/*', '--files -g src/**/q.py', '--files -g *[!t]', '--files -g ?.?', '--files -g **', '--files -g *', '--files -g src/*', '--files -g !src/*/', '--files --ignore-file ../rules',
             '--files --ignore-file-case-insensitive', '--files .', '--files ./', '--files ../plain', '--files src', '--files src/', '--files nested', '-c foo', '--files --one-file-system', '--files -0'):
    c(['--sort', 'path'] + line.split(), 'repo')
for line in ('--files', '--files --no-require-git', '--files --no-ignore'):
    c(['--sort', 'path'] + line.split(), 'plain')
for line in ('--files', '--files ..', '--files --no-ignore-parent', '--files ../deep', '--files er'):
    c(['--sort', 'path'] + line.split(), 'repo/src/deep')
c('--files --sort path', 'repo/nested')
for args, data in ((['foo'], b'a\nfoo\n'), (['-n', 'foo'], b'a\nfoo'), (['-H', 'foo'], b'foo\n'), (['foo', '-'], b'foo\n'), (['-c', 'x'], b''), (['', '-c'], b'a\n\nb\n'), (['-o', ''], b'abc\n'),
                   (['--count-matches', ''], b'abc\n'), (['--color', 'always', 'x*'], b'axxb\n'), (['-o', 'x*'], b'axxb\n'), (['-r', '-', 'x*'], b'axxb\n'), (['a.b'], b'a\xffb\n'), (['(?-u)a.b'], b'a\xffb\n'),
                   (['(?-u)\\xff'], b'a\xffb\n'), (['-r', '$1a-${1}a-$$-$x-$2-${x}-$9', '(?P<x>o)(b)'], b'foobar\n'), (['-r', '$'], b'f\n'), (['-f', '-', 'a.txt'], b'foo bar\n'), (['--json', 'foo'], b'foo "\t\x01\\\n'),
                   (['-U', 'a$'], b'a\n\n'), (['-U', '\\n'], b'a\n\nb'), (['--json', 'foo'], b'foo\0bar\nfoo\n'), (['^'], b''), (['-v', 'x'], b''), (['-v', 'x'], b'\n\n'), (['--', '-x'], b'-x\n'), (['foo', '-q'], b'foo\n'), ([''], b'\n')):
    c(args, stdin=data)

# syntax of the regular expressions, one by one
TEXT = 'aab]/-{} foo.bar(x)[y] A1_b2 ñandú 日本語 ٣ \t"q" k2 aaa abab Foo\n'.encode()
for p in (r'a{', 'a{}', '{', 'a{,2}', 'a**', '^*', r'\1', r'\q', '[a', '[z-a]', 'a)', '*', '(?<n>a)(?<n>b)', r'\p{Foo}', '(?z)a', '[[:foo:]]', r'\xZ', '(?=a)', 'a{3,2}', '[]a]', r'[a-\d]', r'\/', r'\-', '[a&&b',
          '(?P<1a>x)', r'\e', 'a|*', '()', '|a', r'\_', r'\é', 'a++', r'\0', r'[\b]', r'\K', 'a}', ']', '[^]a]', '[a-]', '[-a]', '[a-c&&b-d]', '[a-z--b-y]', '[a-c~~b-d]', '[[a-c][x]]', '[^[a-z]]', r'[\w&&[^a-z]]',
          r'[[:alpha:]]+', '[[:^alpha:]]+', '[[:word:]]+', r'\w+', r'\W+', r'\d+', r'\D+', r'\s+', r'\S+', r'\b\w', r'\w\b', r'\B\w', r'\<\w', r'\w\>', r'\b{start}\w', r'\w\b{end}', r'\b{start-half}.', r'.\b{end-half}',
          '(?i)foo', '(?i:f)oo', 'a(?i)B', '(?-i)Foo', '(?x) f o o # c\n', '(?U)a+', '(?U)a+?', 'a+?', 'a*?b', 'a??b', '(a|ab)(b|ab)*', 'a{2}', 'a{2,}', 'a{1,2}?', '(a*)+', '(a*)*b', '(|a)+', '(a|b)*?A', r'\x61', r'\x{65e5}', r'\u65e5', r'\U000065e5',
          r'\p{Han}+', r'\p{L}+', r'\p{Lu}', r'\P{L}+', r'\pN', r'\p{^L}+', r'\p{script=Han}', r'\p{Greek}', r'(?i)\p{Lu}+', r'(?-u:\w)+', r'(?-u)\W+', '日|本', '[日本]+', '[^日]+', 'ñ.n', '^aa', 'Foo$', '^$', r'\AFoo', r'Foo\z', r'\t', r'[\t"]+', '.', '.{5}',
          '(?s).+', '(?m)^a', '(?-m)^a', 'foo|foo.bar', 'foo.bar|foo', '(?:foo|f)(?:o|oo)?', '(((a)))', 'x{0}', 'a{0,3}', '[a-c]{3}', r'\.', r'\[y\]', '[.]', r'[\]]', r'[\-a]', 'a(?:)b', '(?:)', '(?i)[^a-z]+', r'(\w+) (\w+)', 'a.*b', 'a.*?b', r'(?i)É|Ú', '(?P<a>a)(?P<b>b)', '#', '(?x)[a b]+', '(?', '(?i', '(?i-', '(?--i)a', '(?<', '(?<>a)', 'a\\', '[a\\', '[[a]', '[a--]', '[&&a]', '[a&&]', '[^a&&a]', 'a{1', 'a{1,', 'a{1x}', 'a{ 2 }', '(?R)a'):
    c(['-n', '--column', '-o', '-e', p], stdin=TEXT)
    c(['--color=always', '-e', p], stdin=TEXT)
    c(['-r', '<$0|$1>', '-e', p], stdin=TEXT)

# ------------------------------------------------------------ random cases
rnd = random.Random(seed)
fixed_cases = len(cases)


def atom(depth):
    k = rnd.random()
    if k < .45:
        return rnd.choice(['a', 'b', 'c', 'A', 'é', '日', ' ', '_', '1', 'ab', 'ba', 'abc'])
    if k < .6:
        return rnd.choice(['.', r'\w', r'\d', r'\s', r'\W', r'\S', '[ab]', '[^a]', '[a-c]', '[^é]', '[[:alpha:]]', r'\D'])
    if k < .7:
        return rnd.choice(['^', '$', r'\b', r'\B', r'\<', r'\>', ''])
    if depth > 2:
        return 'a'
    return rnd.choice(['(%s)', '(?:%s)', '(?i:%s)', '(?:%s)', '(%s)']) % regex(depth + 1)


def regex(depth=0):
    parts = []
    for _ in range(rnd.randint(1, 3)):
        s = ''
        for _ in range(rnd.randint(1, 3)):
            a = atom(depth)
            if a and rnd.random() < .35:
                if len(a) > 1 and a[0] not in '([\\':
                    a = '(?:%s)' % a
                a += rnd.choice(['*', '+', '?', '*?', '+?', '??', '{2}', '{1,2}', '{0,2}?', '{2,}'])
            s += a
        parts.append(s)
        if rnd.random() < .6:
            break
    return '|'.join(parts)


def text():
    return ''.join(rnd.choice(['a', 'b', 'c', 'a', 'b', 'A', 'B', ' ', '_', '1', 'é', '日', 'ab', '\n', '\n', '-', '\udcff' if rnd.random() < .1 else 'c']) for _ in range(rnd.randint(0, 70))) + rnd.choice(['', '\n'])


for _ in range(count):
    opts = []
    for o, p in (('-i', .2), ('-w', .15), ('-x', .05), ('-v', .1), ('-U', .15), ('-n', .4), ('--column', .25), ('-b', .1), ('-c', .05), ('--count-matches', .07), ('-l', .03), ('--vimgrep', .06), ('--json', .06),
                 ('--trim', .05), ('-S', .05), ('--color=always', .3), ('-H', .1), ('--crlf', .03), ('--passthru', .03), ('--stop-on-nonmatch', .03), ('--stats', .03), ('--multiline-dotall', .05), ('--no-unicode', .0)):
        if rnd.random() < p and o not in skip:
            opts.append(o)
    if rnd.random() < .3:
        opts.append('-o')
    if rnd.random() < .2:
        opts += ['-r', rnd.choice(['X', '<$0>', '$1', '[$1$2]', ''])]
    if rnd.random() < .25:
        opts.append(rnd.choice(['-A1', '-B1', '-C1', '-A2', '-C3']))
    if rnd.random() < .08:
        opts.append('-m%d' % rnd.randint(1, 3))
    if rnd.random() < .06:
        opts += ['-M%d' % rnd.randint(1, 12)] + ['--max-columns-preview'] * rnd.randint(0, 1)
    for _ in range(1 if rnd.random() < .85 else 2):
        opts += ['-e', regex()]
    c(opts, stdin=text().encode('utf-8', 'surrogateescape'))


def glob():
    # without "//" and [!a]: there ripgrep differs from git ([!a] matches a slash), rg here does not
    return re.sub('//+', '/', ''.join(rnd.choice(['*', '**', '/', '/', 'a', 'b', 'src', 'deep', '.txt', '.c', '?', '[a-c]', '*.', 'k', '{a,b}', 'x', '**/', '/**']) for _ in range(rnd.randint(1, 5))))


for _ in range(count // 5):
    c(['--sort', 'path', '--files', '-u'] + ['-g' + rnd.choice(['', '', '!']) + glob() for _ in range(rnd.randint(1, 3))], 'repo')
for i in range(count // 10):
    d = 'gi/%d' % i
    w(d + '/.gitignore', re.sub('//+', '/', '\n'.join(rnd.choice(['', '', '!', '/']) + glob() + rnd.choice(['', '', '/']) for _ in range(rnd.randint(1, 5)))) + '\n')
    for f in ('a', 'b.txt', 'src/a', 'src/b', 'src/deep/a.c', 'src/deep/x', 'a.c', 'x/a/b', 'k/src/k', 'x/b.txt'):
        w('%s/%s' % (d, f))
    c(['--files', '--sort', 'path', '--no-require-git'], d)

# ------------------------------------------------------------ compare
def norm(out, args=()):
    if '-U' in args and '-o' in args:  # which empty matches -U -o shows has no rule worth copying
        out = re.sub(rb'(?m)^(<stdin>:)?(\d+:)*\n', b'', re.sub(rb'\x1b\[[0-9;]*m', b'', out))
    if any(a.startswith('-m') or a.startswith('--stop') for a in args):
        out = re.sub(rb'"bytes_searched":\d+|\d+ bytes searched', b'searched', out)
    out = re.sub(rb'"elapsed(_total)?":\{[^}]*\}', b'"elapsed"', out)
    return re.sub(rb'\n[0-9.]+ seconds', b'\nN seconds', out)


def execute(cmd, case):
    args, cwd, stdin = case
    kw = {'stdin': subprocess.DEVNULL} if stdin is None else {'input': stdin}
    try:
        p = subprocess.run(cmd + args, cwd=os.path.join(root, cwd), env=env, capture_output=True, timeout=20, **kw)
    except subprocess.TimeoutExpired:
        return 'timeout', b'', b''
    return p.returncode, norm(p.stdout, args), p.stderr


def compare(case):
    return case, execute([ref], case), execute([box, 'rg', *(['-j', jobs] if jobs else [])], case)


def expectations():
    bad = 0
    for args, cwd, stdin, rc, out in (
            (['-n', 'foo', 'a.txt'], '', None, 0, b'1:foo bar\n5:foo foo\n'),
            (['--files', '--sort', 'path'], 'repo/src', None, 0, b'build/p.c\ndeep/r.py\n'),
            (['-o', r'\d+'], '', b'a1b22\n', 0, b'1\n22\n'),
            (['-r', '$2$1', '(a)(b)'], '', b'xaby\n', 0, b'xbay\n'),
            (['-U', 'y\\nz'], '', b'x\ny\nz\n', 0, b'y\nz\n'),
            (['foo', 'nope'], '', None, 2, b''),
            (['zzz', 'a.txt'], '', None, 1, b''),
            # the rule /a/b/z.txt of the parent holds here too (ripgrep 14 misses it)
            (['--files', '--sort', 'path'], 'repo/a', None, 0, b'k.txt\n'),
            # time linear in the input
            (['-c', '(a*)*b|(a|aa)+$'], '', b'a' * 200000 + b'c\n', 1, b''),
            (['-o', '-r', '$1', '(a*)c$'], '', b'a' * 100000 + b'\nac\n', 0, b'a\n')):
        got = execute([box, 'rg'], (args, cwd, stdin))
        if got[:2] != (rc, out):
            bad += 1
            print('FAIL', args, got)
    return bad


try:
    failed = expectations()
    total = 10
    if ref:
        with concurrent.futures.ThreadPoolExecutor(min(8, os.cpu_count() or 1)) as pool:
            for case, r, n in pool.map(compare, cases):
                total += 1
                if r[:2] != n[:2] or bool(r[2]) != bool(n[2]):
                    failed += 1
                    if failed <= int(os.environ.get('SHOW', 12)):
                        print('FAIL', case[0], case[1], (case[2] or b'')[:300])
                        print('  ref:', r[0], r[1][:400], r[2][:200])
                        print('  new:', n[0], n[1][:400], n[2][:200])
    print(f'rg: {total - failed}/{total} passed ({fixed_cases} fixed and {len(cases) - fixed_cases} random comparisons, seed {seed})' if ref else f'rg: {total - failed}/{total} passed (no ripgrep to compare with)')
finally:
    shutil.rmtree(work, ignore_errors=True)
sys.exit(1 if failed else 0)
