# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""Shared by the tests that compare applets with the installed original, if there is one."""
import os, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

ENV = dict(os.environ, LC_ALL='C.UTF-8', LANGUAGE='C', TZ='UTC', COLUMNS='80')
ENV.pop('LS_COLORS', None)
REFERENCES = set()


def reference(name):
    """The original of an applet: None if it is missing or a multi-call binary like cmdbox itself."""
    path = shutil.which(name)
    if path is None or os.path.basename(os.path.realpath(path)) in ('cmdbox', 'busybox', 'toybox'):
        return None
    REFERENCES.add(path)
    return path


class Checks:
    def __init__(self, label, box):
        self.label, self.box = label, os.path.abspath(box)
        self.done = self.failed = 0
        self.cases = []

    def check(self, ok, what, *details):
        self.done += 1
        if not ok:
            self.failed += 1
            if self.failed <= int(os.environ.get('SHOW', 20)):
                print('FAIL', what, *('\n   ' + repr(d)[:int(os.environ.get('WIDTH', 700))] for d in details))
        return ok

    def run(self, cmd, stdin=b'', cwd=None, env=None, timeout=30):
        e = dict(ENV, **(env or {}))
        try:
            # messages begin with argv[0]: the bare name, as from a shell
            argv = [os.path.basename(cmd[0]), *cmd[1:]] if cmd[0] in REFERENCES else cmd
            p = subprocess.run(argv, executable=cmd[0], input=stdin, capture_output=True, cwd=cwd, env=e, timeout=timeout)
        except subprocess.TimeoutExpired:
            return 'timeout', b'', b''
        return p.returncode, p.stdout, p.stderr

    def applet(self, name, *args, **kw):
        return self.run([self.box, name, *args], **kw)

    def expect(self, name, args, out, rc=0, stdin=b'', **kw):
        got = self.applet(name, *args, stdin=stdin, **kw)
        self.check(got[:2] == (rc, out), [name, *args], (rc, out), got)

    def same(self, name, args, stdin=b'', norm=None, stderr=False, **kw):
        """Remember a comparison with the original; compare() runs them side by side."""
        if reference(name):
            self.cases.append((name, args, stdin, norm, stderr, kw))

    def compare(self):
        def one(case):
            name, args, stdin, norm, stderr, kw = case
            a = self.run([reference(name), *args], stdin=stdin, **kw)
            b = self.applet(name, *args, stdin=stdin, **kw)
            if norm:
                a, b = (a[0], norm(a[1]), a[2]), (b[0], norm(b[1]), b[2])
            n = 3 if stderr else 2
            return a[:n] == b[:n], [name, *args], stdin[:200], a, b
        with ThreadPoolExecutor(8) as pool:
            for ok, what, *details in pool.map(one, self.cases):
                self.check(ok, what, *details)
        self.cases = []

    def finish(self):
        self.compare()
        print(f'{self.label}: {self.done - self.failed}/{self.done} checks passed')
        sys.exit(self.failed > 0)
