"""Compare the zsh of cmdbox with what the real one did (zsh_expected.json, see zsh_reference.py).
usage: zsh_compat.py <cmdbox> [-v] [-e] [case number]...   -e: compare the messages too"""
import json, os, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
sys.dont_write_bytecode = True
from zsh_reference import here, read_cases, run

# times and process numbers differ from run to run
LOOSE = {'time -p'}

args = [a for a in sys.argv[2:] if a.isdigit()]
verbose, errors = '-v' in sys.argv, '-e' in sys.argv
box = str(Path(sys.argv[1]).resolve())
expected = json.loads((here / 'zsh_expected.json').read_text())
cases = [(i, c) for i, c in enumerate(read_cases()) if not args or str(i) in args]
bad = 0
with tempfile.TemporaryDirectory() as links, ThreadPoolExecutor(4) as pool:
    os.symlink(box, links + '/zsh')
    for (i, case), got in zip(cases, pool.map(lambda c: run(links + '/zsh', c[1], links), cases)):
        want = expected[case]
        same = got[:2] == want[:2] and (not errors or got[2] == want[2] or any(x in case for x in LOOSE))
        if same:
            continue
        bad += 1
        print(f'--- case {i}: {case[:300]}')
        for name, w, g in zip(('stdout', 'status', 'stderr'), want, got):
            if w != g or verbose:
                w, g = str(w).split('\n'), str(g).split('\n')
                print(f'  {name}:')
                for k in range(max(len(w), len(g))):
                    a, b = w[k] if k < len(w) else None, g[k] if k < len(g) else None
                    if a != b or verbose:
                        print(f'    {"=" if a == b else "!"} want {a!r}\n      got  {b!r}')
print(f'zsh_compat: {len(cases) - bad}/{len(cases)} agree')
sys.exit(bad > 0)
