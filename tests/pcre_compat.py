# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""rg -P and grep -P: fixed expectations, and comparison with ripgrep and GNU grep on many expressions."""
import os, random, sys

from reftools import Checks, reference

t = Checks('pcre', sys.argv[1])
if os.environ.get('RG_REFERENCE'):
    import reftools
    reftools.REFERENCES.add(os.environ['RG_REFERENCE'])
rg = os.environ.get('RG_REFERENCE') or reference('rg')
gnu = reference('grep')
if gnu and b'GNU grep' not in t.run([gnu, '--version'])[1]:
    gnu = None

text = '''foo bar foobar
abcabc xyzzy 12 345 6789
The quick brown fox jumps over the lazy dog
aaa bbb aaab baaa
(a(b)c(d(e)f)g) ((x) [y] {z}
"quoted \\" string" 'single' "" key=value; key2 = "v 2"
2024-01-31 12:34:56 +0900 foo@example.com http://x.y/z?q=1#f
日本語 テキスト ÉCOLE école Straße ＡＢＣ
\ttab\tand  spaces   end 
racecar level noon abba civic
<b>bold</b><i>it</i> <a href="x">link</a>
FOO Foo fOO BAR

x
foofoofoo barbar aXbXc
1.5e10 -3 +7 0x1F 077 1,234,567
'''.encode()
patterns = r'''foo(?=bar)
foo(?!bar)
(?<=foo)bar
(?<!foo)bar
(\w)\1
(\w)(\w)\2\1
(\w+) \1
(?<x>\w+)\s+\k<x>
\b(\w)(\w)?(\w)?\w?\3\2\1\b
\((?:[^()]|(?R))*\)
(\((?:[^()]++|(?1))*\))
^(?:(.)(?=.*(\1(?(2)\2))$))+.?\2$
(?>a+)b
a++b
a*+a
(?i)foo
(?i:FOO) bar
\bfoo\b
foo\K\w+
\Kfoo
\w+(?<=o)
\d{2,3}
\d{2,3}?
\d{2,}+
[[:alpha:]]+
[^[:space:]]+
[[:^alpha:]]+
\p{Lu}
\p{L}+
\P{L}+
\p{Han}+
\p{Katakana}+
\x{65e5}
\x41
\Q(a(\E
[\w.]+@[\w.]+
(?:https?|ftp)://\S+
(["'])(?:\\.|(?!\1).)*\1
<(\w+)[^>]*>.*?</\1>
(?|a(b)|x(y))\1?
(a)|b
(?(?=a)ab|b)
(a)?b(?(1)c|d)
(?<n>a)?b(?(<n>)c|a)
^$
^
$
\Bo
o\B
.
\X
\R
\h+
\H+
\v
\N+
(?s).+
(?x) f o o  # comment
(?xx)[a b]+
(?-i)FOO
(?U)a+
(?U)a+?
a{2}
a{2}{2}
a{,2}b
x{
{1
[]a]+
[^]a]+
[a\]]+
[\d\-x]+
[a-c-e]+
[\x61-\x63]+
\cI
\t
\011
\o{141}
\e
(?=(\w+))\1
(?=(\w{3}))
(?:(?=(\w))\w)+
(?<=\s)\w+(?=\s)
(?<=a|bc|bcd)[a-z]
(?<!a|bc)[a-z]
(?<=^|\s)\w
(?<=\bfoo)b
(*FAIL)|foo
a(*SKIP)(*F)|\w
"[^"]*"(*SKIP)(*F)|\w+
a+(*COMMIT)b
a+(*PRUNE)b
(?:a(*THEN)x|abc)
(?:foo(*ACCEPT)x|bar)
(?:(a)|b)*
(?:(a)|(b))+
(a|ab)(c|bcd)?
(a*)*
(a*)+
(?:a*?)*b
(?:|a)+b
(\w)+\1
(?<d>\d+)(?:-(?&d))+
(?(DEFINE)(?<num>\d+))(?&num):(?&num)
\d+(?!\d|\.)
(?i)straße
(?i)ÉCOLE
(?i)[é]cole
(?i)(f)\1?oo
\w+$
^\w+
\A\w
\w\z
\w\Z
\Gfoo
\bthe\b|\bfox\b
(?=.*fox)(?=.*dog)The
^(?!.*foo).+
^((?!foo).)*$
(foo)+
(?:foo){2,}
(?:foo){2}?
(b.r)\1
(?1)(o)f
([ab]+?)\1
(?<=(?<!f)o)b
(?<=f(?=o)o)o
(.)(.)(?-1)\1
(?+1)(\d)
\g1(\w)
(\w)\g{1}
(\w)\g{-1}
(\w)(?P=a)
(?P<a>\w)(?P=a)
(?P<a>\w)(?P>a)
(?'q'\w)\k'q'
(?J)(?:(?<n>a)|(?<n>b))\k<n>
[\p{Lu}\d]+
[^\p{L}\s]+
[\h,]+
\s\S\s
(a(?i)b)c
(?i)a(?-i)B
\bкириллица|テ
(ab?c?)+
((a)|(b)|(c))+
(\w+)\s(?!\1)
(?:x|(y))(?(1)z)
(?<!\d)\d{3}(?!\d)
(?:(\d+)(?:,|$))+
(a
a)
[a
(?<=a+)b
\2(a)
(?P<n
*a
a**
(?<n>a)(?<n>b)
\p{Foo}
[[:foo:]]
a{3,2}
(?z)
(?(1)a|b|c)
(?&no)
\k<no>
[b-a]
(?#comment)foo
foo(?#x)+
(?#open
\
[\
\Qab
()
(?:)
|
a||b
(?=)
(?!)
\w+?\b
\w+?(?=r)
(.+?),(.+)
(.+),(.+?)
([^,]*,){2}
(?:.*?\bfoo\b){2}
(\d+)\.?(\d*)(?:e(\d+))?
\bk\w+\s*=\s*(?:"([^"]*)"|(\w+))
0x[0-9A-F]+
(?<![\w.])[-+]?\d+(?![\w.,])'''.split('\n')

if rg:
    # for -o and -r ripgrep looks at the end of the line before, too: \A, ^$ and look-behind differ there
    beyond = {'^$', '^', r'\A\w', r'(?<=\s)\w+(?=\s)', '^((?!foo).)*$'}
    for p in patterns:
        for args in (['-n'], ['-c', '-i']) if p in beyond else (['-n'], ['-o', '-n', '--column'], ['-r', '<$1|$2>'], ['-c', '-i']):
            a = t.run([rg, '-P', *args, '--', p], stdin=text)
            b = t.applet('rg', '-P', *args, '--', p, stdin=text)
            # the original gives up on an unbounded look-behind with its own offsets
            t.check((a[0], a[1]) == (b[0], b[1]), ['rg', '-P', *args, p], a, b)
    for args in (['-U', r'end \nrace'], ['-U', r'(?s)foo.*?\n\n'], ['-U', r'^\w+$'], ['-U', '-o', r'(\w)\n\1'], ['-w', 'foo|bar'], ['-x', r'\w'], ['-F', '-w', 'foo'], ['-F', '(a(b)'], ['-S', 'foo'], ['-S', 'Foo'], ['-S', r'\Woo'], ['-v', 'foo'], ['--no-unicode', r'\w+', '-o'],
                 ['-e', '(f)oo', '-e', r'(b)ar\w', '-r', '[$1$2]'], ['--json', r'(?<=o)b'], ['-q', 'foo(?=b)'], ['--engine=auto', '-o', r'(\w)\1'], ['--auto-hybrid-regex', 'fo+'], ['--crlf', r'g$'], ['-m1', 'foo'], ['-A1', '-B1', 'racecar(?= )'], ['--pcre2-version', '-q'][:0] or ['--vimgrep', 'a(?=b)']):
        a = t.run([rg, *(['-P'] if '--engine=auto' not in args and '--auto-hybrid-regex' not in args else []), *args], stdin=text)
        b = t.applet('rg', *(['-P'] if '--engine=auto' not in args and '--auto-hybrid-regex' not in args else []), *args, stdin=text)
        if '--json' in args:
            a, b = [(x[0], x[1].split(b'"elapsed')[0]) for x in (a, b)]
        t.check(a[:2] == b[:2], ['rg', *args], a, b)
if gnu:
    for p in patterns:
        for args in (['-n'], ['-o'], ['-iow'], ['-x']):
            if args == ['-x'] and ('#' in p or p.startswith(r'\Q')):  # they swallow the end of the wrapped expression
                continue
            a = t.run([gnu, '-P', *args, '--', p], stdin=text)
            b = t.applet('grep', '-P', *args, '--', p, stdin=text)
            t.check((a[0], a[1]) == (b[0], b[1]), ['grep', '-P', *args, p], a, b)

    # random expressions over a small alphabet
    def rand(r, depth=0):
        k = r.random()
        if depth > 3 or k < .35:
            return r.choice(['a', 'b', 'c', '.', '[ab]', '[^a]', r'\w', 'ab', r'\1', r'\b', '^', '$', '(?i:B)'])
        x = rand(r, depth + 1)
        if k < .6:
            return x + rand(r, depth + 1)
        if k < .7:
            return f'(?:{x}|{rand(r, depth + 1)})'
        if k < .8:
            return f'({x})'
        if k < .92:
            return f'(?:{x})' + r.choice(['*', '+', '?', '*?', '+?', '??', '{2}', '{1,2}', '{0,2}?', '*+', '++'])
        return r.choice(['(?=', '(?!', '(?>', '(?:']) + x + ')'
    r = random.Random(3)
    lines = '\n'.join(''.join(r.choice('aabbcB') for _ in range(r.randint(0, 9))) for _ in range(40)).encode() + b'\n'
    for i in range(500):
        p = '(a|b)?' + rand(r) if i % 2 else '(' + rand(r).replace('\\1', 'a') + ')' + rand(r)
        t.cases.append(('grep', ['-nP', '--', p], lines, None, False, {}))
        t.cases.append(('grep', ['-oP', '--', p], lines, None, False, {}))
    t.compare()

t.expect('grep', ['-oP', r'foo\K\w+'], b'bar\nfoofoo\n', stdin=text)
t.expect('rg', ['-oP', r'(\w)\1{2}'], b'aaa\nbbb\naaa\naaa\n', stdin=text)
t.expect('rg', ['-P', '(a'], b'', rc=2, stdin=text)
rc, out, err = t.applet('grep', '-P', r'^(a+)+$', stdin=b'a' * 40 + b'!\n', timeout=60)
t.check(rc == 2 and b'limit' in err, 'too much backtracking is reported', rc, err)
t.finish()
