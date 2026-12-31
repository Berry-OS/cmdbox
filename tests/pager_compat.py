"""less and more on a terminal: what the screen shows after some keys, also for a file that is
larger than the memory they may use.
usage: pager_compat.py CMDBOX"""
import fcntl, os, pty, re, resource, select, struct, sys, tempfile, termios, time

box = os.path.abspath(sys.argv[1])
bad = checks = 0
HEIGHT, WIDTH = 11, 40


def session(argv, keys, limit=0, stdin=None):
    """The screens (lists of lines) after the start and after every key."""
    pid, fd = pty.fork()
    if pid == 0:
        for k in ('LESS', 'MORE', 'LESSOPEN', 'LESSCLOSE'):
            os.environ.pop(k, None)
        os.environ['TERM'] = 'xterm'
        if stdin:
            os.dup2(os.open(stdin, os.O_RDONLY), 0)
        time.sleep(0.1)  # until the size is set
        if limit:
            resource.setrlimit(resource.RLIMIT_AS, (limit, limit))
        os.execv(box, [box] + argv)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', HEIGHT, WIDTH, 0, 0))
    buf = b''

    def upto(done):
        nonlocal buf
        end = time.time() + 60
        while not done(buf):
            if not select.select([fd], [], [], max(0, end - time.time()))[0]:
                raise SystemExit(f'pager hangs: {argv} {buf[-300:]}')
            try:
                part = os.read(fd, 65536)
            except OSError:
                return
            if not part:
                return
            buf += part

    screens = []
    for k in [None] + keys:
        if k is not None:
            buf = b''
            os.write(fd, k.encode())
        upto(lambda b: b'\x1b[0m\x1b[K' in b)
        s = buf[buf.rfind(b'\x1b[H') + 3:].decode(errors='replace').replace('\x1b[7m', '').replace('\x1b[0m', '')
        screens.append([x for x in re.sub(r'\x1b\[K|\r', '', s).split('\n')])
    buf = b''
    os.write(fd, b'q')
    upto(lambda b: False)
    os.waitpid(pid, 0)
    return screens


def check(what, got, want):
    global bad, checks
    checks += 1
    if got != want:
        bad += 1
        print('FAIL', what, '\n got', got, '\nwant', want)


with tempfile.TemporaryDirectory() as d:
    os.chdir(d)
    n = 3000000
    with open('big', 'w') as f:
        f.write(''.join(f'line {i} of the text\n' for i in range(1, n + 1)))
    with open('mix', 'w') as f:
        f.write('one\n\n\n\n\ttab\n' + 'x' * 100 + '\nctl\x01\n\x1b[31mred\x1b[m\n' + ''.join(f'{i}\n' for i in range(20)) + 'END')
    big = lambda a: [f'line {i} of the text' for i in range(a, a + 10)]
    for limit in (0, 40 << 20):  # the file has 72 MB
        for argv, stdin in ((['less', 'big'], None), (['less'], 'big')):
            keys = [' ', 'j', 'G', 'k', 'g', '/line 1777777 \r', 'n', '?line 1000000 \r', 'b', '\x1b[F', '\x1b[5~']
            got = session(argv, keys, limit, stdin)
            want = [1, 11, 12, n - 9, n - 10, 1, 1777777, 1777777, 1000000, 999990, n - 9, n - 19]
            check((argv, limit), [x[:10] for x in got], [big(a) for a in want])
        check('+N', session(['less', '+2000000', 'big'], [], limit)[0][:10], big(2000000))
        check('+/', session(['less', '+/2500000', 'big'], [], limit)[0][:10], big(2500000))
        check('-N', session(['less', '-N', '+/2500000', 'big'], [], limit)[0][:10], [f'{2500000 + i:7} ' + x for i, x in enumerate(big(2500000))])
    s = session(['less', 'big'], ['G', '='])
    check('END', s[1][10], 'big (END)')
    check('=', s[2][10], f'big lines {n - 9}-{n}/{n}')
    s = session(['less', 'mix'], ['j', 'j', 'j', 'j', 'j', 'j', 'k', 'G', '?ctl\r'])
    x = 'x' * 40
    rows = ['one', '', '', '', '        tab', x, x, 'x' * 20, 'ctl^A', '\x1b[31mred\x1b[m'] + [str(i) for i in range(20)] + ['END']
    check('long lines', [y[:10] for y in s], [rows[i:i + 10] for i in (0, 1, 2, 3, 4, 5, 6, 5, 21, 8)])
    s = session(['less', '-sN', 'mix'], ['j', 'j'])
    rows = ['      1 one', '      2 ', '      5         tab', '      6 ' + 'x' * 32] + ['        ' + 'x' * 32] * 2 + ['        xxxx', '      7 ctl^A', '      8 \x1b[31mred\x1b[m', '      9 0', '     10 1', '     11 2']
    check('-s -N', [y[:10] for y in s], [rows[i:i + 10] for i in (0, 1, 2)])
    s = session(['less', '-S', 'mix'], ['G'])
    check('-S', s[0][5], 'x' * 100)
    s = session(['more', 'mix'], [' '])
    check('more', [y[10] for y in s], ['--More--(32%)', '--More--(64%)'])
    open('empty', 'w').close()
    check('empty', session(['less', 'empty'], ['G', 'j'])[2], ['~'] * 10 + ['empty (END)'])
print(f'{checks - bad} of {checks} pager checks passed')
sys.exit(bad > 0)
