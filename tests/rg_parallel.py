# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""rg: several processes must print what one prints, byte for byte and in the same order."""
import gzip, os, random, re, shutil, subprocess, sys, tempfile, time

box = os.path.abspath(sys.argv[1])
r = random.Random(int(os.environ.get('SEED', 1)))
work = tempfile.mkdtemp()
root = work + '/t'
words = 'error warning static int foo bar Foo über naïve return zebra linux size_t the of and ERROR'.split()
for k in range(700):
    d = os.path.join(root, *(f'd{r.randrange(6)}' for _ in range(r.randrange(4))))
    os.makedirs(d, exist_ok=True)
    lines = 0 if k % 40 == 0 else r.randrange(6000) if k % 25 == 0 else r.randrange(60)
    data = ''.join(' '.join(r.choice(words) for _ in range(r.randrange(12))) + '\n' for _ in range(lines)).encode()
    if k % 30 == 1:
        data = data[:len(data) // 2] + b'\0\1' + data[len(data) // 2:]
    if k % 37 == 2:
        data = data[:-1]
    name = f'{d}/f{k}' + r.choice(['.c', '.h', '.txt', ''])
    if k % 29 == 3:
        name, data = name + '.gz', gzip.compress(data)
    with open(name, 'wb') as f:
        f.write(data)
os.makedirs(root + '/d0', exist_ok=True)
os.makedirs(root + '/.git', exist_ok=True)  # whatever is above does not count
with open(root + '/d0/.gitignore', 'w') as f:
    f.write('*.txt\n[bad\n')
with open(root + '/.ignore', 'w') as f:
    f.write('f1*\n')
with open(root + '/d0/script', 'w') as f:
    f.write('#!/bin/sh\ncase $1 in *.h) echo no >&2; exit 3;; esac\ntr a-z A-Z\n')
os.chmod(root + '/d0/script', 0o755)

CASES = [
    ['foo'], ['-n', 'foo'], ['--heading', 'foo'], ['--heading', '-C1', 'zebra'], ['-C2', 'zebra'], ['-B1', 'zebra', '--no-filename'],
    ['-c', 'foo'], ['--count-matches', 'foo'], ['-l', 'zebra'], ['--files-without-match', 'zebra'], ['-v', 'foo'], ['--passthru', 'foo'],
    ['--json', 'zebra'], ['--stats', 'foo'], ['-c', '--stats', 'foo'], ['--color=always', '-n', 'foo'], ['--vimgrep', 'foo'],
    ['-i', 'error|warning'], ['(?i)error|zebra foo'], ['-U', 'foo\\nbar'], ['-o', '-r', '<$0>', 'f..'], ['-a', 'foo'], ['--binary', 'foo'],
    ['-z', 'foo'], ['--pre', root + '/d0/script', 'FOO'], ['-uuu', 'foo'], ['-m1', 'foo'], ['--max-columns', '20', 'foo'], ['.'],
    ['foo', '.', 'missing', 'd1', 'd0/script'], ['foo', 'd1', '-'], ['--sort', 'modified', '-c', 'foo'], ['--sortr', 'path', 'foo'],
    ['-P', '(?<=foo )bar'], ['-P', '(a+)+$|foo'], ['nothing-like-this'], ['-e', 'foo', '-e', 'zebra', '-w'], ['--null', '-l', 'foo'], ['-q', 'foo'], ['-q', 'nothing-like-this'], ['--no-messages', 'foo', 'missing', '.'],
]


def run(jobs, args):
    p = subprocess.run([box, 'rg', f'-j{jobs}', *args], cwd=root, capture_output=True, timeout=60,
                       **(dict(input=b'a foo from outside\n') if '-' in args else dict(stdin=subprocess.DEVNULL)))
    out = re.sub(rb'\d+\.\d+ seconds', b'N seconds', p.stdout)
    out = re.sub(rb'"elapsed(_total)?":\{[^}]*\}', b'', out)
    err = p.stderr
    if '--pre' in args:  # the program writes to stderr itself
        err = b'\n'.join(sorted(err.split(b'\n')))
    return p.returncode, out, err


bad = done = 0
try:
    for args in CASES:
        one = run(1, args)
        for jobs in (2, 5, 16):
            many = run(jobs, args)
            done += 1
            if one != many:
                bad += 1
                print('FAIL', f'-j{jobs}', args, one[0], many[0], len(one[1]), len(many[1]), one[2][:300], many[2][:300])
    # a reader that goes away takes the workers with it
    p = subprocess.Popen([box, 'rg', '-j8', '-uuu', '.'], cwd=root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
    p.stdout.read(100)
    p.stdout.close()
    p.wait(20)
    time.sleep(0.3)
    left = [d for d in os.listdir('/proc') if d.isdigit() and os.path.exists(f'/proc/{d}/cwd') and os.path.realpath(f'/proc/{d}/cwd') == os.path.realpath(root)]
    done += 1
    if left:
        bad += 1
        print('FAIL workers left behind', left)
finally:
    shutil.rmtree(work, ignore_errors=True)
print(f'rg, several processes: {done - bad}/{done} passed')
sys.exit(1 if bad else 0)
