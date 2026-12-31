"""gawk differential checks: the commands of gawk_cases.txt against what GNU awk 5.3.2 printed.
Usage: gawk_compat.py CMDBOX [FILTER]          compare with gawk_expected.json
       gawk_compat.py --record GAWK            write gawk_expected.json (needs GNU awk)"""
import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

here = Path(__file__).resolve().parent
cases = (here / 'gawk_cases.txt').read_text().rstrip('\n').split('\n%%\n')
expected_file = here / 'gawk_expected.json'
record = sys.argv[1] == '--record'
program = str(Path(sys.argv[2 if record else 1]).resolve())


def run(case, bin_dir):
    with tempfile.TemporaryDirectory() as d:
        env = {'PATH': bin_dir + ':' + os.environ['PATH'], 'LC_ALL': 'C.UTF-8', 'TZ': 'Asia/Tokyo', 'HOME': d}
        if 'LD_LIBRARY_PATH' in os.environ:
            env['LD_LIBRARY_PATH'] = os.environ['LD_LIBRARY_PATH']
        if record and 'AWKPATH' in os.environ:
            env['AWKPATH'], env['AWKLIBPATH'] = os.environ['AWKPATH'], os.environ.get('AWKLIBPATH', '')
        try:
            p = subprocess.run(['/bin/bash', '-c', case], cwd=d, env=env, stdin=subprocess.DEVNULL, capture_output=True, start_new_session=True, timeout=30)
        except subprocess.TimeoutExpired:
            return ['timeout', '', False]
        return [p.returncode, p.stdout.decode(errors='backslashreplace'), bool(p.stderr)]


with tempfile.TemporaryDirectory() as bin_dir:
    os.symlink(program, bin_dir + '/gawk')
    chosen = [c for c in cases if record or len(sys.argv) < 3 or sys.argv[2] in c]
    with ThreadPoolExecutor(6) as pool:
        results = list(pool.map(lambda c: run(c, bin_dir), chosen))
if record:
    expected_file.write_text(json.dumps(dict(zip(cases, results)), ensure_ascii=False, indent=1) + '\n')
    print(f'{len(cases)} cases recorded')
    sys.exit()
expected = json.loads(expected_file.read_text())
bad = 0
for case, got in zip(chosen, results):
    if got[:2] != expected[case][:2] or (got[2] and not expected[case][2]):
        bad += 1
        print(f'FAIL {case}\n  gawk: {expected[case]}\n  ours: {got}')
print(f'{len(chosen) - bad}/{len(chosen)} gawk compatibility checks passed')
sys.exit(bad != 0)
