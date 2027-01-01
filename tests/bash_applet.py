"""The `bash` applet against the real bash: stdout and exit status of the scripts in bash_cases.txt,
which start `bash` themselves too (options, startup files, scripts, standard input).
usage: bash_applet.py <cmdbox> [cases]   (without the real bash: its recorded results, bash_reference.py)"""
import os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
sys.dont_write_bytecode = True
from bash_reference import LATER, Reference

binary = str(Path(sys.argv[1]).resolve())
ref = Reference('bash_applet')
real = ref.real
version = LATER
if real:
    version = int(subprocess.run([real, '--norc', '-c', 'echo $((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1]))'],
                                 capture_output=True, text=True).stdout.strip() or 0)
if version < 502:
    print('bash older than 5.2: bash applet comparison skipped')
    sys.exit(0)
path = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(__file__).with_name('bash_cases.txt')
cases = [c.strip('\n') for c in path.read_text().split('\n%%\n')]
if version < LATER:  # ${ command; } is new in 5.3
    cases = [c for c in cases if '${ ' not in c and '${|' not in c]


def run(program, script, links):
    with tempfile.TemporaryDirectory() as d:
        env = {'PATH': (links + ':' if links else '') + os.environ['PATH'], 'HOME': d, 'LC_ALL': 'C.UTF-8'}
        try:
            r = subprocess.run(['bash', '-c', script], executable=program, capture_output=True, start_new_session=True, timeout=20, input=b'l1\nl2\n', cwd=d, env=env)
        except subprocess.TimeoutExpired:
            return ('TIMEOUT', None, b'')
        return (r.stdout.replace(d.encode(), b'@D'), r.returncode, r.stderr)


failures = []
with tempfile.TemporaryDirectory() as links, ThreadPoolExecutor(min(8, os.cpu_count() or 1)) as pool:
    os.symlink(binary, links + '/bash')
    os.symlink(binary, links + '/sh')
    wants = list(pool.map(lambda c: ref.want(c, lambda: run(real, c, None)[:2]), cases))
    gots = pool.map(lambda c: run(links + '/bash', c, links), cases)
    for c, want, got in zip(cases, wants, gots):
        if want and want != got[:2]:
            failures.append((c, want, got))
for c, want, got in failures[:20]:
    print('FAIL', c, '\n  want', want, '\n  got ', got)
if failures:
    sys.exit(1)
print(f'{len(cases) - ref.skipped} bash applet checks passed' + ref.done())
