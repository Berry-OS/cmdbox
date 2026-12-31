"""Record what the real zsh does with zsh_cases.txt, for zsh_compat.py (which then needs no zsh).
usage: zsh_reference.py <zsh> [module directory]   writes zsh_expected.json"""
import json, os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

here = Path(__file__).parent


def read_cases():
    return [c.strip('\n') for c in (here / 'zsh_cases.txt').read_text().split('\n%%\n')]


def run(program, script, links, prefix='', extra={}):
    d = tempfile.mkdtemp()
    try:
        env = {'PATH': f'{links}:/usr/bin:/usr/sbin', 'HOME': d, 'LC_ALL': 'C.UTF-8', 'TERM': 'xterm', **extra}
        try:
            r = subprocess.run(['zsh', '-f', '-c', prefix + script], executable=program, capture_output=True, start_new_session=True,
                               timeout=15, input=b'l1\nl2\n', cwd=d, env=env)
        except subprocess.TimeoutExpired:
            return ['TIMEOUT', None, '']
        out = [t.replace(d.encode(), b'@D').replace(str(links).encode(), b'@L').decode(errors='surrogateescape')
               for t in (r.stdout, r.stderr)]
        return [out[0], r.returncode, out[1]]
    finally:
        shutil.rmtree(d, ignore_errors=True)


if __name__ == '__main__':
    zsh = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory() as links, ThreadPoolExecutor(4) as pool:
        prefix = ''
        if len(sys.argv) > 2:  # a zsh that is not installed
            mods, share = Path(sys.argv[2]).resolve(), Path(zsh).parent.parent / 'share/zsh/5.9/functions'
            prefix = f'module_path=({mods}); fpath=({share}); '
            Path(links, 'zsh').write_text(f'#!/bin/bash\nexec -a zsh {zsh} "$@"\n')
            os.chmod(links + '/zsh', 0o755)
        else:
            os.symlink(zsh, links + '/zsh')
        cases = read_cases()
        done = dict(zip(cases, pool.map(lambda c: run(zsh, c, links, prefix), cases)))
    (here / 'zsh_expected.json').write_text(json.dumps(done, indent=0, ensure_ascii=True) + '\n')
    print(len(done), 'recorded')
