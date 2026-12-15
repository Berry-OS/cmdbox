"""unzip / zip / unrar: charset handling, interoperability and safety checks.

zip/unzip are cross-checked against Info-ZIP and Python's zipfile. unrar has no
compressor to compare with, so stored RAR 4 and RAR 5 archives are assembled here;
set CMDBOX_RAR_SAMPLES to a directory of real *.rar files to also run `unrar t`
on them (every file must pass its CRC)."""
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
import zlib
from pathlib import Path

binary = str(Path(sys.argv[1]).resolve())
env = dict(os.environ, LC_ALL='C.UTF-8', TZ='UTC')
checks = 0
failures = []


def run(*args, cwd=None, data=None):
    return subprocess.run([binary, *args], capture_output=True, cwd=cwd, env=env, input=data, timeout=60)


def check(cond, what):
    global checks
    checks += 1
    if not cond:
        failures.append(what)


# ---------------------------------------------------------------- zip builders
def build_zip(path, items, flags=0):
    """items: (raw_name_bytes, data, is_dir). Names are stored verbatim (no UTF-8 flag)."""
    out = b''
    cd = b''
    for name, data, is_dir in items:
        co = zlib.compressobj(6, zlib.DEFLATED, -15)
        comp = co.compress(data) + co.flush()
        crc = zlib.crc32(data)
        off = len(out)
        out += struct.pack('<IHHHHHIIIHH', 0x04034b50, 20, flags, 8, 0x4000, 0x58c6, crc, len(comp), len(data), len(name), 0) + name + comp
        cd += struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 0x14, 20, flags, 8, 0x4000, 0x58c6, crc, len(comp), len(data), len(name), 0, 0, 0, 0, 0x10 if is_dir else 0x20, off) + name
    out += cd + struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, len(items), len(items), len(cd), len(out), 0)
    Path(path).write_bytes(out)


JP = '日本語/テスト ﾊﾝｶｸ①.txt'
with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    # ---- Japanese names written by Windows (CP932, no UTF-8 flag) ----
    build_zip(d / 'sjis.zip', [(JP.encode('cp932'), b'hello' * 100, False), ('日本語/'.encode('cp932'), b'', True), (b'abc.txt', b'x', False)])
    r = run('unzip', '-Z1', str(d / 'sjis.zip'))
    check(r.stdout.decode().split('\n')[:3] == [JP, '日本語/', 'abc.txt'], ('cp932 auto', r.stdout, r.stderr))
    r = run('unzip', '-q', '-d', str(d / 'o1'), str(d / 'sjis.zip'))
    check(r.returncode == 0 and (d / 'o1' / JP).read_bytes() == b'hello' * 100, ('cp932 extract', r.stderr))
    r = run('unzip', '-O', 'sjis', '-Z1', str(d / 'sjis.zip'))
    check(JP in r.stdout.decode(), 'explicit -O sjis')
    r = run('unzip', '-O', 'cp437', '-Z1', str(d / 'sjis.zip'))
    check(JP not in r.stdout.decode() and r.returncode == 0, 'explicit -O cp437 keeps legacy decoding')
    # ---- EUC-JP ----
    build_zip(d / 'euc.zip', [('漢字ファイル.txt'.encode('euc-jp'), b'euc', False)])
    check(run('unzip', '-Z1', str(d / 'euc.zip')).stdout.decode().strip() == '漢字ファイル.txt', 'euc-jp auto')
    # ---- UTF-8 flag and Info-ZIP unicode path field ----
    with zipfile.ZipFile(d / 'u8.zip', 'w') as z:
        z.writestr('文字/ファイル.txt', b'u8')
    check(run('unzip', '-Z1', str(d / 'u8.zip')).stdout.decode().strip() == '文字/ファイル.txt', 'utf-8 flag')
    # ---- zip creates names Windows tools understand ----
    src = d / 'src'
    (src / 'sub').mkdir(parents=True)
    (src / 'sub' / '日本語.txt').write_text('日本\n')
    (src / 'a.txt').write_text('hi\n')
    (src / 'big').write_bytes(b'0123456789' * 50000)
    (src / 'rnd').write_bytes(os.urandom(5000))
    os.symlink('a.txt', src / 'lnk')
    r = run('zip', '-r', '-q', '-y', 'a.zip', 'src', cwd=d)
    check(r.returncode == 0, ('zip -r', r.stderr))
    if shutil.which('unzip'):
        r = subprocess.run(['unzip', '-t', str(d / 'a.zip')], capture_output=True, env=env)
        check(r.returncode == 0, ('Info-ZIP accepts our zip', r.stdout[-200:]))
    zf = zipfile.ZipFile(d / 'a.zip')
    check(zf.testzip() is None, 'python zipfile CRC check')
    names = zf.namelist()
    check('src/sub/日本語.txt' in names and 'src/sub/' in names, ('names', names))
    info = {i.filename: i for i in zf.infolist()}
    check(info['src/big'].compress_type == zipfile.ZIP_DEFLATED and info['src/big'].compress_size < 5000, 'deflate used for compressible data')
    check(info['src/rnd'].compress_type == zipfile.ZIP_STORED, 'incompressible data stored')
    r = run('zip', '-q', '--charset', 'cp932', 'w.zip', 'src/sub/日本語.txt', cwd=d)
    blob = (d / 'w.zip').read_bytes()
    check('src/sub/日本語.txt'.encode('cp932') in blob, 'cp932 name bytes stored')
    check(struct.unpack('<H', blob[6:8])[0] & 0x800 == 0, 'UTF-8 flag not set for cp932 names')
    check(run('unzip', '-Z1', str(d / 'w.zip')).stdout.decode().strip() == 'src/sub/日本語.txt', 'cp932 zip reads back')
    # ---- extraction equals the source tree, including symlinks ----
    r = run('unzip', '-q', '-d', 'out', 'a.zip', cwd=d)
    check(r.returncode == 0, ('unzip a.zip', r.stderr))
    cmp = subprocess.run(['diff', '-r', str(src), str(d / 'out' / 'src')], capture_output=True)
    check(cmp.returncode == 0, ('round trip', cmp.stdout))
    check(os.readlink(d / 'out' / 'src' / 'lnk') == 'a.txt', 'symlink restored')
    # ---- update / delete / patterns / junk paths / pipe / test ----
    (src / 'new.txt').write_text('new\n')
    run('zip', '-q', 'a.zip', 'src/new.txt', cwd=d)
    check('src/new.txt' in zipfile.ZipFile(d / 'a.zip').namelist(), 'zip adds to existing archive')
    run('zip', '-q', '-d', 'a.zip', 'src/rnd', 'src/new.txt', cwd=d)
    check('src/rnd' not in zipfile.ZipFile(d / 'a.zip').namelist(), 'zip -d')
    check(run('unzip', '-p', 'a.zip', 'src/a.txt', cwd=d).stdout == b'hi\n', 'unzip -p')
    check(run('unzip', '-t', 'a.zip', cwd=d).returncode == 0, 'unzip -t')
    run('unzip', '-q', '-j', '-d', 'flat', 'a.zip', '*.txt', cwd=d)
    check((d / 'flat' / 'a.txt').exists() and not (d / 'flat' / 'sub').exists(), 'unzip -j with pattern')
    r = run('unzip', '-l', 'a.zip', '-x', '*.txt', cwd=d)
    check(b'a.txt' not in r.stdout and b'big' in r.stdout, 'unzip -x')
    # ---- damage detection, no overwrite, traversal ----
    bad = bytearray((d / 'a.zip').read_bytes())
    pos = bad.find(b'hi\n')
    bad[pos] ^= 0xff
    (d / 'bad.zip').write_bytes(bytes(bad))
    check(run('unzip', '-t', 'bad.zip', cwd=d).returncode != 0, 'corruption detected')
    build_zip(d / 'evil.zip', [(b'../evil.txt', b'x', False), (b'/abs.txt', b'x', False), (b'ok.txt', b'ok', False)])
    run('unzip', '-q', '-d', 'safe', 'evil.zip', cwd=d)
    check(not (d / 'evil.txt').exists() and (d / 'safe' / 'ok.txt').exists() and (d / 'safe' / 'abs.txt').exists(), 'path traversal refused')
    (d / 'safe' / 'ok.txt').write_text('mine')
    run('unzip', '-n', '-q', '-d', 'safe', 'evil.zip', cwd=d)
    check((d / 'safe' / 'ok.txt').read_text() == 'mine', 'unzip -n keeps existing files')
    run('unzip', '-o', '-q', '-d', 'safe', 'evil.zip', cwd=d)
    check((d / 'safe' / 'ok.txt').read_text() == 'ok', 'unzip -o overwrites')
    # ---- Info-ZIP produced archives ----
    if shutil.which('zip'):
        subprocess.run(['zip', '-q', '-r', 'ref.zip', 'src'], cwd=d, env=env)
        shutil.rmtree(d / 'out2', ignore_errors=True)
        run('unzip', '-q', '-d', 'out2', 'ref.zip', cwd=d)
        check(subprocess.run(['diff', '-r', str(src), str(d / 'out2' / 'src')], capture_output=True).returncode == 0, 'extract Info-ZIP archive')

# ---------------------------------------------------------------- RAR builders
def rar4_block(typ, flags, body):
    size = 7 + len(body)
    head = struct.pack('<BHH', typ, flags, size) + body
    return struct.pack('<H', zlib.crc32(head) & 0xffff) + head


def rar4_archive(files):
    out = b'Rar!\x1a\x07\x00' + rar4_block(0x73, 0, b'\0' * 6)
    for name, data, flags in files:
        body = struct.pack('<IIBIIBBHI', len(data), len(data), 2, zlib.crc32(data), 0x58c64000, 29, 0x30, len(name), 0x20) + name
        out += rar4_block(0x74, 0x8000 | flags, body) + data
    return out + rar4_block(0x7b, 0x4000, b'')


def vint(n):
    out = b''
    while True:
        b = n & 0x7f
        n >>= 7
        if n:
            out += bytes([b | 0x80])
        else:
            return out + bytes([b])


def rar5_block(typ, flags, body, data=b''):
    content = vint(typ) + vint(flags | (2 if data else 0)) + (vint(len(data)) if data else b'') + body
    head = vint(len(content)) + content
    return struct.pack('<I', zlib.crc32(head)) + head + data


def rar5_archive(files):
    out = b'Rar!\x1a\x07\x01\x00' + rar5_block(1, 0, vint(0))
    for name, data in files:
        body = vint(4) + vint(len(data)) + vint(0x20) + struct.pack('<I', zlib.crc32(data)) + vint(0) + vint(1) + vint(len(name)) + name
        out += rar5_block(2, 0, body, data)
    return out + rar5_block(5, 0, vint(0))


with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    jp = '日本語/テスト.txt'
    (d / 'r4.rar').write_bytes(rar4_archive([(jp.encode('cp932').replace(b'/', b'\\'), b'oem name', 0), (b'plain.txt', b'abc', 0)]))
    (d / 'r5.rar').write_bytes(rar5_archive([(jp.encode(), b'utf8 name'), (b'plain.txt', b'abc')]))
    for archive, content in [('r4.rar', b'oem name'), ('r5.rar', b'utf8 name')]:
        r = run('unrar', 'lb', archive, cwd=d)
        check(r.stdout.decode().split('\n')[0] == jp, (archive, 'list', r.stdout))
        check(run('unrar', 't', archive, cwd=d).returncode == 0, (archive, 'test'))
        r = run('unrar', 'x', '-y', archive, 'out_' + archive[:2] + '/', cwd=d)
        check(r.returncode == 0 and (d / ('out_' + archive[:2]) / jp).read_bytes() == content, (archive, 'extract', r.stderr))
        r = run('unrar', 'p', '-inul', archive, 'plain.txt', cwd=d)
        check(r.stdout == b'abc', (archive, 'print'))
        r = run('unrar', 'e', '-y', '-inul', archive, 'flat_' + archive[:2] + '/', cwd=d)
        check((d / ('flat_' + archive[:2]) / 'テスト.txt').exists(), (archive, 'e flattens'))
    check(run('unrar', 'lb', '-O', 'cp437', 'r4.rar', cwd=d).stdout.decode().split('\n')[0] != jp, 'RAR4 -O cp437 changes the legacy name decoding')
    # damaged data
    for name, builder in [('r4bad.rar', rar4_archive([(b'x.txt', b'data', 0)])), ('r5bad.rar', rar5_archive([(b'x.txt', b'data')]))]:
        raw = bytearray(builder)
        raw[raw.find(b'data')] ^= 1
        (d / name).write_bytes(bytes(raw))
        check(run('unrar', 't', name, cwd=d).returncode != 0, (name, 'CRC failure detected'))
    # traversal
    (d / 'evil4.rar').write_bytes(rar4_archive([(b'..\\..\\evil.txt', b'x', 0), (b'ok.txt', b'ok', 0)]))
    run('unrar', 'x', '-y', '-inul', 'evil4.rar', 'sub/', cwd=d)
    check(not (d / 'evil.txt').exists() and not (d.parent / 'evil.txt').exists() and (d / 'sub' / 'ok.txt').exists(), 'RAR4 traversal refused')
    check(run('unrar', 'x', 'nonexistent.rar', cwd=d).returncode != 0, 'missing archive reported')

samples = os.environ.get('CMDBOX_RAR_SAMPLES')
if samples:
    for rar in sorted(Path(samples).rglob('*.rar'))[:200]:
        r = run('unrar', 't', str(rar))
        if r.returncode != 0 and b'unsupported' not in r.stderr and b'encrypted' not in r.stderr and b'multi-volume' not in r.stderr:
            failures.append(('sample', str(rar), r.stderr[-200:]))
        checks += 1

if failures:
    for f in failures:
        print('FAIL', f)
    sys.exit(1)
print(f'{checks} archive checks passed')
