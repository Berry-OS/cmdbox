"""What the real bash does, for sh_compat.py, bash_compat.py and bash_applet.py: asked directly where it is installed,
otherwise read from bash_expected.json (where cmdbox has replaced it).
usage: bash_reference.py <cmdbox>   writes bash_expected.json; needs the real bash 5.3 or later in $PATH"""
import json, os, shutil, signal, subprocess, sys
from pathlib import Path

here = Path(__file__).resolve().parent
file = here / 'bash_expected.json'
# started in the background, the tests would hand down that these are ignored
signal.signal(signal.SIGINT, signal.default_int_handler)
signal.signal(signal.SIGQUIT, signal.SIG_DFL)
LATER = 503  # ${ command; } is new in 5.3


def real_bash():
    path = shutil.which('bash')
    if path and b'cmdbox' not in subprocess.run([path, '--version'], capture_output=True).stdout:
        return path
    return None


class Reference:
    def __init__(self, test):
        self.test, self.real, self.recording = test, real_bash(), 'BASH_RECORD' in os.environ
        self.saved = {}
        self.skipped = 0
        if not self.real:
            data = json.loads(file.read_text())
            self.saved = data[test]
            self.other_user = os.getuid() != data['uid']

    def want(self, key, run):
        """(stdout, status) of the real bash: run() asks it. None: not known here."""
        if self.real:
            got = run()
            if self.recording:
                again = run()  # what differs from run to run is of no use later
                self.saved[key] = [got[0].decode('latin-1'), got[1]] if got == again and got[0] != 'TIMEOUT' else None
            return got
        x = self.saved.get(key)
        if x is None or self.other_user and ('UID' in key or 'id -u' in key):
            self.skipped += 1
            return None
        return x[0].encode('latin-1'), x[1]

    def done(self):
        if self.recording:
            Path(os.environ['BASH_RECORD'], self.test).write_text(json.dumps(self.saved))
        if self.real:
            return ''
        return ' (recorded results of the real bash' + (f', {self.skipped} not comparable here' if self.skipped else '') + ')'


if __name__ == '__main__':
    import tempfile
    if not real_bash():
        sys.exit('the real bash is needed')
    with tempfile.TemporaryDirectory() as d:
        tests = 'sh_compat', 'bash_compat', 'bash_applet'
        ps = [subprocess.Popen([sys.executable, here / (t + '.py'), sys.argv[1]], env={**os.environ, 'BASH_RECORD': d}) for t in tests]
        if any([p.wait() for p in ps]):
            sys.exit('not recorded: there are differences')
        data = {'uid': os.getuid(), **{t: json.loads(Path(d, t).read_text()) for t in tests}}
    file.write_text(json.dumps(data, indent=0, sort_keys=True) + '\n')
