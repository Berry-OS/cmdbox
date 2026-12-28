"""split: names, ways to cut, commands as output, errors. Expectations follow GNU coreutils.
usage: split_compat.py CMDBOX"""
import os, subprocess, sys, tempfile

box = os.path.abspath(sys.argv[1])
seq = lambda a, b: ''.join(f'{i}\n' for i in range(a, b + 1))
bad = checks = 0


def run(cmd, data=b''):
    with tempfile.TemporaryDirectory() as d:
        os.mkdir(d + '/bin')
        os.symlink(box, d + '/bin/split')
        os.mkdir(d + '/w')
        open(d + '/w/n', 'w').write(seq(1, 100))
        r = subprocess.run(['bash', '-c', cmd], cwd=d + '/w', input=data, capture_output=True, timeout=30,
                           env={'PATH': d + '/bin:/usr/bin:/bin', 'LC_ALL': 'C', 'SHELL': '/bin/sh'})
        files = {f: open(f'{d}/w/{f}', errors='replace').read() for f in sorted(os.listdir(d + '/w')) if f != 'n' and os.path.isfile(f'{d}/w/{f}')}
        return r.returncode, r.stdout.decode(), r.stderr.decode(), files


def check(cmd, rc=0, out='', err='', files=None, names=None, data=b''):
    global bad, checks
    checks += 1
    got = run(cmd, data)
    ok = got[0] == rc and got[1] == out and (err in got[2] if err else got[2] == '')
    if files is not None:
        ok = ok and got[3] == files
    if names is not None:
        ok = ok and list(got[3]) == names
    if not ok:
        bad += 1
        print('FAIL', cmd, str(got)[:600])


letters = 'abcdefghijklmnopqrstuvwxyz'
two = [a + b for a in letters for b in letters]
# names
check('split -l 50 n', files={'xaa': seq(1, 50), 'xab': seq(51, 100)})
check('split -50 n y', files={'yaa': seq(1, 50), 'yab': seq(51, 100)})
check('split -da3 -l 50 n', names=['x000', 'x001'])
check('split -dl 50 --additional-suffix=.t n p.', names=['p.00.t', 'p.01.t'])
check('split --numeric-suffixes=8 -l 25 n', names=['x08', 'x09', 'x10', 'x11'])
check('split --hex-suffixes=e -l 25 n', names=['x0e', 'x0f', 'x10', 'x11'])
check('split -d -l 1 n', names=[f'x{i:02}' for i in range(90)] + [f'x{i}' for i in range(9000, 9010)])
check('seq 660 | split -l 1', names=sorted(['x' + t for t in two[:650]] + ['xzaa' + c for c in letters[:10]]))
check('split -a 1 -l 3 n; ls | wc -l', out='27\n', err='output file suffixes exhausted')
check('split -a 1 -d -l 10 n', names=[f'x{i}' for i in range(10)])
check('split -a 0 -l 50 n', names=['xaa', 'xab'])
check('split -n 101 -d n; ls x* | sed -n "1p;\\$p"', out='x000\nx100\n')
check('split -n 3 --numeric-suffixes=1 n', names=['x01', 'x02', 'x03'])
check('split --verbose -l 50 n', out="creating file 'xaa'\ncreating file 'xab'\n")
check('split n', files={'xaa': seq(1, 100)})
check('split', files={})
check('split -l 1', files={'xaa': 'a\n', 'xab': 'b'}, data=b'a\nb')
# ways
check('split -b 100 n; cat x* | cmp - n; stat -c %s x*', out='100\n100\n92\n')
check('split -C 9', files={'xaa': 'abc\ndef\n', 'xab': '123456789', 'xac': '012\nx'}, data=b'abc\ndef\n123456789012\nx')
check('split -n 3', files={'xaa': 'abc', 'xab': 'de', 'xac': 'fg'}, data=b'abcdefg')
check('split -n 5', files={'xaa': 'a', 'xab': 'b', 'xac': '', 'xad': '', 'xae': ''}, data=b'ab')
check('split -e -n 5', files={'xaa': 'a', 'xab': 'b'}, data=b'ab')
check('split -n 2/3', out='de', files={}, data=b'abcdefg')
check('split -n l/3', files={'xaa': 'a\nbb\n', 'xab': 'ccc\n', 'xac': 'd\n'}, data=b'a\nbb\nccc\nd\n')
check('split -n l/4', files={'xaa': 'aaaaaaaaaa\n', 'xab': '', 'xac': '', 'xad': 'b\n'}, data=b'aaaaaaaaaa\nb\n')
check('split -e -n l/4', files={'xaa': 'aaaaaaaaaa\n', 'xab': 'b\n'}, data=b'aaaaaaaaaa\nb\n')
check('split -n l/2/3', out='ccc\n', files={}, data=b'a\nbb\nccc\nd\n')
check('split -n l/7 n; cat x* | cmp - n; tail -qc1 x* | wc -l; ls x* | wc -l', out='7\n7\n')
check('for i in 1 2 3 4 5 6 7; do split -n l/$i/7 n; done | cmp - n')
check('split -n r/3', files={'xaa': '1\n4\n7', 'xab': '2\n5\n', 'xac': '3\n6\n'}, data=b'1\n2\n3\n4\n5\n6\n7')
check('split -n r/2/3', out='2\n5\n', files={}, data=b'1\n2\n3\n4\n5\n6\n7')
check('split -n r/3', files={'xaa': '1\n', 'xab': '', 'xac': ''}, data=b'1\n')
check('split -e -n r/3', files={'xaa': '1\n'}, data=b'1\n')
check('split -u -n r/2 n; sort -n x* | cmp - n')
check('seq 200000 | split -n r/3; paste -d "\\n" xaa xab xac | head -n 200000 | md5sum; seq 200000 | md5sum',
      out=(__import__('hashlib').md5(seq(1, 200000).encode()).hexdigest() + '  -\n') * 2)
check("split -t , -l 2", files={'xaa': 'a,b,', 'xab': 'c'}, data=b'a,b,c')
check("split -t '\\0' -l 1", files={'xaa': 'a\0', 'xab': 'b\0'}, data=b'a\0b\0')
# commands
check("split -l 50 --filter='gzip > $FILE.gz' n; zcat xaa.gz xab.gz | cmp - n", names=['xaa.gz', 'xab.gz'])
check("split -n r/2 --filter='sort -rn | head -n 1' n", out='99\n100\n')
check("split -l 40 --filter='echo $FILE; cat >/dev/null' n q", out='qaa\nqab\nqac\n', files={})
check("split -b 100 --filter='exit 3' n", rc=3, err='with FILE=xaa, exit 3 from command: exit 3')
check("seq 300000 | split -b 1M --filter='head -n 1'", out='1\n' + run("seq 300000 | tail -c +1048577 | head -n 1")[1])
# errors
check('split -l 0 n', 1, err="invalid number of lines: '0'")
check('split -b x n', 1, err="invalid number of bytes: 'x'")
check('split -n 0 n', 1, err="invalid number of chunks: '0'")
check('split -n 4/3 n', 1, err="invalid chunk number: '4'")
check('split -l 5 -b 5 n', 1, err='cannot split in more than one way')
check('split -t ab n', 1, err="multi-character separator 'ab'")
check('split --additional-suffix=a/b n', 1, err="invalid suffix 'a/b', contains directory separator")
check('split -n 1/2 --filter=cat n', 1, err='--filter does not process a chunk extracted to standard output')
check('split -a 1 -n 30 n', 1, err='the suffix length needs to be at least 2')
check('split --numeric-suffixes=100 n', 1, err='start value is too large for the suffix length')
check('split nofile', 1, err="cannot open 'nofile' for reading: No such file or directory")
check('mkdir d; split d', 1, err='Is a directory')
check('split -l 5 n no/dir', 1, err='no/diraa: No such file or directory')
check('cp n xab; split -l 50 xab; cmp n xab', err="'xab' would overwrite input; aborting")
check('ln -s /dev/full xaa; split n; echo $?', out='1\n', err='xaa: No space left on device')
print(f'{checks - bad} of {checks} split checks passed')
sys.exit(bad > 0)
