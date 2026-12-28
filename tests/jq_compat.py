# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""jq: recorded answers of jq 1.8.1 (jq_cases.jsonl), then random programs next to the installed jq."""
import json, os, random, shutil, sys, tempfile

from reftools import Checks, reference

t = Checks('jq', sys.argv[1])
base = tempfile.mkdtemp(prefix='cmdbox-jq-')
for name, text in {
    'a.jq': 'def g: 5; def h($x): $x+1; def i: g;\n',
    'd.json': '[1,2]\n',
    'e.json': '1 2\n',
    'p.jq': '1 +\n',
    'p2.jq': '# c\ndef f: 3;\nf\n',
}.items():
    with open(os.path.join(base, name), 'w') as f:
        f.write(text)

# each line: arguments, input, exit status, output (bytes as Latin-1), environment
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'jq_cases.jsonl')) as f:
    for line in f:
        args, stdin, rc, out, *env = json.loads(line)
        t.expect('jq', args, out.encode('latin1'), rc, stdin=stdin.encode('latin1'), cwd=base, env=dict({'LC_ALL': 'C', 'HOME': base}, **(env[0] if env else {})))

# what the recorded version does not have, or gets wrong
for args, stdin, out in (
    (['-c', '[leaf_paths]'], b'{"a":[1,{"b":2}]}', b'[["a",0],["a",1,"b"]]\n'),
    (['-r', '@base32, (@base32|@base32d)'], b'"hello"', b'NBSWY3DP\nhello\n'),
    (['-c', 'from_entries'], b'[{"k":"b","v":false},{"key":"a","value":null}]', b'{"b":false,"a":null}\n'),
    (['-c', '[1,[2]]|toarray,(1|toarray)'], b'0', b'[1,[2]]\n[1]\n'),
    (['strftime("%s")'], b'1425599621', b'"1425599621"\n'),
    (['length'], b'[' + b'1,' * 200000 + b'1]', b'200001\n'),
    (['reduce range(200000) as $i ([];.[$i]=$i)|length'], b'0', b'200000\n'),
    (['def f: if .>=300000 then . else .+1|f end; f'], b'0', b'300000\n'),
    (['[limit(5;repeat(1))]|length'], b'0', b'5\n'),
):
    t.expect('jq', args, out, stdin=stdin, cwd=base, env={'TZ': 'Asia/Tokyo'})

# ---------- random programs ----------
rnd = random.Random(int(os.environ.get('SEED', 1)))
DATA = [
    b'{"a":[1,2,{"b":null}],"b":{"a":"x","c":[3,1,2]},"c":"foo bar"}',
    b'[1,-2.5,"a","B\\u00e9",null,true,[1,[2]],{"a":1}]',
    b'"one, two  three"',
    b'[{"a":1,"b":"x"},{"a":3,"b":"y"},{"a":1,"b":"z"}]',
    b'null',
    b'17',
]
ATOMS = '. .a .b .c .[0] .[-1] .[] .[1:] .[:2] .. 1 2 -1 0.5 "a" "x" null true [] {} $v .a? .[]? length keys add type tostring tojson not reverse sort unique first last min max to_entries flatten any all empty input_line_number ascii_downcase explode floor sqrt values scalars paths tonumber'.split()


def program(depth):
    if depth == 0 or rnd.random() < 0.15:
        return rnd.choice(ATOMS)
    p = lambda: program(depth - 1)
    return rnd.choice([
        lambda: f'{p()}|{p()}',
        lambda: f'({p()},{p()})',
        lambda: f'({p()}{rnd.choice(["+", "-", "*", "/", "%", "==", "!=", "<", "<=", " and ", " or ", "//"])}{p()})',
        lambda: f'[{p()}]',
        lambda: f'{{a:{p()},"b":({p()})}}',
        lambda: f'if {p()} then {p()} else {p()} end',
        lambda: f'(try ({p()}) catch .)',
        lambda: f'(({p()})?)',
        lambda: f'({p()} as $v|{p()})',
        lambda: f'({p()} as [$v]|{p()})',
        lambda: f'(reduce ({p()}) as $v (0;{p()}))',
        lambda: f'(foreach ({p()}) as $v (.;{p()};{p()}))',
        lambda: f'({rnd.choice([".a", ".[0]", ".[]?", ".b.c", ".[1:]", "..", ".a,.b"])}{rnd.choice(["=", "|=", "+=", "//="])}{p()})',
        lambda: f'{rnd.choice(["map", "select", "sort_by", "group_by", "unique_by", "min_by", "max_by", "path", "paths", "del", "to_entries|map", "any", "all", "first", "last", "isempty", "with_entries", "map_values", "recurse_down?//walk"])}({p()})'.replace('recurse_down?//', ''),
        lambda: f'(label $out|{p()}|if {p()} then .,break $out else . end)',
        lambda: f'(def f(g): {p()}|g; f({p()}))',
        lambda: f'limit({rnd.randrange(4)};{p()})',
        lambda: f'"<\\({p()})>"',
        lambda: f'@{rnd.choice(["json", "csv", "tsv", "html", "sh", "uri", "base64"])}',
        lambda: f'(try test({p()}) catch "no")',
        lambda: f'(try [splits("[ ,]+")] catch .)',
    ])()


for i in range(int(os.environ.get('N', 1500))):
    text = '0 as $v|[limit(60;' + program(rnd.choice([1, 2, 2, 3, 3, 4])) + ')]|tojson|.[:3000]'
    t.same('jq', ['-c', text], stdin=rnd.choice(DATA), timeout=20, env={'HOME': base})
t.compare()
shutil.rmtree(base)
t.finish()
