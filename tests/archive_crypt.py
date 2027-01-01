"""Encrypted and multi-volume archives for unzip / unrar.

ZIP: ZipCrypto and WinZip AES made by Info-ZIP zip and 7-Zip (when installed), split sets by `zip -s`.
RAR: no compressor exists here, so stored RAR 4 / RAR 5 archives are assembled with an independent
Python implementation of the key derivation (hashlib / cryptography), including encrypted headers
and volume sets."""
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

sys.dont_write_bytecode = True
from reftools import reference

try:
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
except ImportError:
    print('cryptography module missing: skipped')
    sys.exit(0)

binary = str(Path(sys.argv[1]).resolve())
env = dict(os.environ, LC_ALL='C.UTF-8', TZ='UTC')
checks = 0
failures = []


def split_zip(whole, stem, size):
    """What `zip -s` makes of an archive: a mark, then the archive in pieces, with the number of the piece in the directory.
    No header is cut in two."""
    data = whole.read_bytes()
    end = data.rindex(b'PK\5\6')
    count, length, at = struct.unpack_from('<HII', data, end + 10)
    entries, i = [], at
    for _ in range(count):
        n = 46 + sum(struct.unpack_from('<3H', data, i + 28))
        entries.append(bytearray(data[i:i + n]))
        i += n
    disks = [bytearray(b'PK\7\x08')]
    starts = [struct.unpack_from('<I', e, 42)[0] for e in entries] + [at]
    for e, a, b in zip(entries, starts, starts[1:]):
        head = 30 + sum(struct.unpack_from('<2H', data, a + 26))
        if len(disks[-1]) + head > size:
            disks.append(bytearray())
        struct.pack_into('<H', e, 34, len(disks) - 1)
        struct.pack_into('<I', e, 42, len(disks[-1]))
        disks[-1] += data[a:a + head]
        a += head
        while a < b:
            if len(disks[-1]) == size:
                disks.append(bytearray())
            part = data[a:min(b, a + size - len(disks[-1]))]
            disks[-1] += part
            a += len(part)
    central = b''.join(entries)
    if len(disks[-1]) + len(central) + 22 > size:
        disks.append(bytearray())
    last, offset = len(disks) - 1, len(disks[-1])
    disks[-1] += central + struct.pack('<4s4H2IH', b'PK\5\6', last, last, count, count, len(central), offset, 0)
    for k, disk in enumerate(disks):
        Path(f'{stem}.zip' if k == last else f'{stem}.z{k + 1:02}').write_bytes(disk)
    check(last > 1, 'several pieces')


def run(*args, cwd=None, data=None):
    return subprocess.run([binary, *args], capture_output=True, cwd=cwd, env=env, input=data, timeout=120, stdin=None if data else subprocess.DEVNULL)


def check(cond, what):
    global checks
    checks += 1
    if not cond:
        failures.append(what)


def cbc(key, iv, data):
    assert len(data) % 16 == 0
    e = Cipher(algorithms.AES(key), modes.CBC(iv)).encryptor()
    return e.update(data) + e.finalize()


def pad16(b):
    return b + b'\0' * (-len(b) % 16)


def vint(n):
    out = b''
    while True:
        b = n & 0x7f
        n >>= 7
        if n:
            out += bytes([b | 0x80])
        else:
            return out + bytes([b])


# ------------------------------------------------------------ RAR 5
def r5_kdf(pw, salt, lg2):
    cnt = 1 << lg2
    pwb = pw.encode()
    key = hashlib.pbkdf2_hmac('sha256', pwb, salt, cnt)
    hkey = hashlib.pbkdf2_hmac('sha256', pwb, salt, cnt + 16)
    v2 = hashlib.pbkdf2_hmac('sha256', pwb, salt, cnt + 32)
    chk = bytearray(8)
    for i in range(32):
        chk[i % 8] ^= v2[i]
    return key, hkey, bytes(chk)


def r5_tweak(hkey, crc):
    import hmac
    d = hmac.new(hkey, struct.pack('<I', crc), 'sha256').digest()
    r = 0
    for i in range(32):
        r ^= d[i] << ((i & 3) * 8)
    return r


def r5_header(typ, hflags, fields, extra=b'', data_size=None):
    f = hflags
    pre = b''
    if extra:
        f |= 1
        pre += vint(len(extra))
    if data_size is not None:
        f |= 2
        pre += vint(data_size)
    content = vint(typ) + vint(f) + pre + fields + extra
    head = vint(len(content)) + content
    return struct.pack('<I', zlib.crc32(head)) + head


def r5_file_part(name, plain_all, part, last, pw=None, lg2=4, tweak=False, split_before=False, split_after=False, total_crc=None):
    """one volume's worth of a stored file; `part` is the plaintext slice stored here"""
    extra = b''
    data = part
    crc_val = zlib.crc32(plain_all)
    if pw is not None:
        salt, iv = os.urandom(16), os.urandom(16)
        key, hkey, chk = r5_kdf(pw, salt, lg2)
        flags = 1 | (2 if tweak else 0)
        rec = vint(0) + vint(flags) + bytes([lg2]) + salt + iv + chk + hashlib.sha256(chk).digest()[:4]
        extra = vint(len(rec) + 1) + vint(1) + rec
        data = cbc(key, iv, pad16(part))
        if tweak:
            crc_val = r5_tweak(hkey, crc_val)
    hflags = (8 if split_before else 0) | (0x10 if split_after else 0)
    ff = 0 if (split_after) else 4  # CRC only in the last part
    fields = vint(ff) + vint(len(plain_all)) + vint(0x20)
    if ff & 4:
        fields += struct.pack('<I', crc_val)
    fields += vint(0) + vint(1) + vint(len(name)) + name
    return r5_header(2, hflags, fields, extra, len(data)) + data


def r5_main(volume=False):
    return r5_header(1, 0, vint(1 if volume else 0))


def r5_end(more=False):
    return r5_header(5, 0, vint(1 if more else 0))


def r5_enc_wrap(blocks, pw, lg2=4):
    """archive-level header encryption: returns bytes after the signature"""
    salt = os.urandom(16)
    key, _, chk = r5_kdf(pw, salt, lg2)
    out = r5_header(4, 0, vint(0) + vint(1) + bytes([lg2]) + salt + chk + hashlib.sha256(chk).digest()[:4])
    for b in blocks:
        iv = os.urandom(16)
        # a block here may be header+data: split at the header boundary
        hdr, data = b
        out += iv + cbc(key, iv, pad16(hdr)) + data
    return out


SIG5 = b'Rar!\x1a\x07\x01\x00'
SIG4 = b'Rar!\x1a\x07\x00'


# ------------------------------------------------------------ RAR 4
def r4_kdf(pw, salt):
    raw = pw.encode('utf-16le') + salt
    h = hashlib.sha1()
    iv = bytearray(16)
    for i in range(0x40000):
        h.update(raw)
        h.update(bytes([i & 255, (i >> 8) & 255, i >> 16]))
        if i % 0x4000 == 0:
            iv[i // 0x4000] = h.copy().digest()[19]
    d = h.digest()
    key = b''.join(d[w * 4:w * 4 + 4][::-1] for w in range(4))
    return key, bytes(iv)


def r4_block(typ, flags, body):
    size = 7 + len(body)
    head = struct.pack('<BHH', typ, flags, size) + body
    return struct.pack('<H', zlib.crc32(head) & 0xffff) + head


def r4_file_part(name, plain_all, part, pw=None, split_before=False, split_after=False, crc=None, enc_hdr_key=None):
    data = part
    flags = 0x8000
    salt = b''
    if pw is not None:
        salt = os.urandom(8)
        key, iv = r4_kdf(pw, salt)
        data = cbc(key, iv, pad16(part))
        flags |= 0x04 | 0x400
    if split_before:
        flags |= 1
    if split_after:
        flags |= 2
    crc = zlib.crc32(plain_all) if crc is None else crc
    body = struct.pack('<IIBIIBBHI', len(data), len(plain_all), 2, crc, 0x58c64000, 29, 0x30, len(name), 0x20) + name + salt
    return r4_block(0x74, flags, body), data


def r4_wrap(hdr, data, pw):
    salt = os.urandom(8)
    key, iv = r4_kdf(pw, salt)
    return salt + cbc(key, iv, pad16(hdr)) + data


def build_all(d):
    secret = 'pässword-日本'
    payload = os.urandom(5000) + b'tail data ' * 300
    # ---- RAR5 single encrypted (with and without tweaked checksum)
    for tweak in (False, True):
        blob = SIG5 + r5_main() + r5_file_part(b'sec.bin', payload, payload, True, pw=secret, tweak=tweak) + r5_end()
        name = 'e5_%d.rar' % tweak
        (d / name).write_bytes(blob)
        r = run('unrar', 'x', '-y', '-inul', '-p' + secret, name, 'o_' + name + '/', cwd=d)
        check(r.returncode == 0 and (d / ('o_' + name) / 'sec.bin').read_bytes() == payload, ('rar5 decrypt', tweak, r.stderr))
        r = run('unrar', 't', '-inul', '-pwrong', name, cwd=d)
        check(r.returncode == 11 and b'incorrect' in r.stderr, ('rar5 wrong password rejected', tweak, r.returncode, r.stderr))
        r = run('unrar', 't', '-inul', name, cwd=d)
        check(r.returncode == 11, ('rar5 no password', r.returncode, r.stderr))
        r = run('unrar', 'lb', name, cwd=d)
        check(r.stdout == b'sec.bin\n', ('rar5 listing without a password', r.stdout))
    # ---- RAR5 encrypted headers
    h = r5_file_part(b'hidden.txt', payload, payload, True, pw=None)
    hdr_len = len(h) - len(payload)
    blob = SIG5 + r5_main()
    enc = r5_enc_wrap([(r5_main(), b''), (h[:hdr_len], h[hdr_len:]), (r5_end(), b'')], secret)
    (d / 'h5.rar').write_bytes(SIG5 + enc)
    r = run('unrar', 'x', '-y', '-inul', '-hp' + secret, 'h5.rar', 'o_h5/', cwd=d)
    check(r.returncode == 0 and (d / 'o_h5' / 'hidden.txt').read_bytes() == payload, ('rar5 encrypted headers', r.stderr))
    r = run('unrar', 'lb', '-pnope', 'h5.rar', cwd=d)
    check(r.returncode == 11, ('rar5 encrypted headers wrong password', r.returncode, r.stderr))
    r = run('unrar', 'lb', 'h5.rar', cwd=d)
    check(r.returncode == 11 and b'password' in r.stderr, ('rar5 encrypted headers need a password', r.stderr))
    # ---- RAR4 encrypted file / encrypted headers
    hdr, data = r4_file_part(b'old.bin', payload, payload, pw=secret)
    (d / 'e4.rar').write_bytes(SIG4 + r4_block(0x73, 0, b'\0' * 6) + hdr + data + r4_block(0x7b, 0x4000, b''))
    r = run('unrar', 'x', '-y', '-inul', '-p' + secret, 'e4.rar', 'o_e4/', cwd=d)
    check(r.returncode == 0 and (d / 'o_e4' / 'old.bin').read_bytes() == payload, ('rar4 decrypt', r.stderr))
    r = run('unrar', 't', '-inul', '-pwrong', 'e4.rar', cwd=d)
    check(r.returncode != 0 and b'wrong password' in r.stderr, ('rar4 wrong password detected', r.returncode, r.stderr))
    hdr, data = r4_file_part(b'old.bin', payload, payload)
    mh = r4_block(0x73, 0x80, b'\0' * 6)
    (d / 'h4.rar').write_bytes(SIG4 + mh + r4_wrap(hdr, data, secret) + r4_wrap(r4_block(0x7b, 0x4000, b''), b'', secret))
    r = run('unrar', 'x', '-y', '-inul', '-hp' + secret, 'h4.rar', 'o_h4/', cwd=d)
    check(r.returncode == 0 and (d / 'o_h4' / 'old.bin').read_bytes() == payload, ('rar4 encrypted headers', r.stderr))
    r = run('unrar', 'lb', '-pnope', 'h4.rar', cwd=d)
    check(r.returncode == 11, ('rar4 encrypted headers wrong password', r.returncode, r.stderr))
    # ---- RAR5 volumes (.partN.rar), also with encryption
    for pw in (None, secret):
        stem = 'v5' + ('e' if pw else '')
        cuts = [0, 1696, 4096, len(payload)]
        for i in range(3):
            part = payload[cuts[i]:cuts[i + 1]]
            blob = SIG5 + r5_main(True) + r5_file_part(b'big.bin', payload, part, i == 2, pw=pw, split_before=i > 0, split_after=i < 2) + r5_end(i < 2)
            (d / f'{stem}.part{i + 1}.rar').write_bytes(blob)
        for start in ('part1', 'part2'):
            outd = f'o_{stem}_{start}'
            r = run('unrar', 'x', '-y', '-inul', *(['-p' + pw] if pw else []), f'{stem}.{start}.rar', outd + '/', cwd=d)
            check(r.returncode == 0 and (d / outd / 'big.bin').read_bytes() == payload, ('rar5 volumes', stem, start, r.stderr))
        os.rename(d / f'{stem}.part3.rar', d / f'{stem}.part3.rar.bak')
        r = run('unrar', 't', '-inul', *(['-p' + pw] if pw else []), f'{stem}.part1.rar', cwd=d)
        check(r.returncode != 0 and b'volume' in r.stderr, ('rar5 missing volume reported', stem, r.stderr))
    # ---- RAR4 volumes: .rar/.r00/.r01 and .partN.rar
    for style in ('old', 'part'):
        cuts = [0, 2000, 4000, len(payload)]
        names = ['vo.rar', 'vo.r00', 'vo.r01'] if style == 'old' else ['vp.part1.rar', 'vp.part2.rar', 'vp.part3.rar']
        for i in range(3):
            part = payload[cuts[i]:cuts[i + 1]]
            hdr, data = r4_file_part(b'vol.bin', payload, part, split_before=i > 0, split_after=i < 2)
            main = r4_block(0x73, 0x01 | 0x100 * (i == 0) | (0x10 if style == 'part' else 0), b'\0' * 6)
            (d / names[i]).write_bytes(SIG4 + main + hdr + data + r4_block(0x7b, 0x4000 | (1 if i < 2 else 0), b''))
        outd = 'o_' + style
        r = run('unrar', 'x', '-y', '-inul', names[0], outd + '/', cwd=d)
        check(r.returncode == 0 and (d / outd / 'vol.bin').read_bytes() == payload, ('rar4 volumes', style, r.stderr))
        r = run('unrar', 'x', '-y', '-inul', names[1], outd + '2/', cwd=d)
        check(r.returncode == 0 and (d / (outd + '2') / 'vol.bin').read_bytes() == payload, ('rar4 volumes from a later volume', style, r.stderr))
    # ---- ZIP: encryption and splitting
    src = d / 'src'
    src.mkdir()
    (src / 'a.txt').write_bytes(b'hello ' * 100)
    (src / 'rnd.bin').write_bytes(os.urandom(250000))
    (src / 'seq.txt').write_text(''.join(f'{i}\n' for i in range(40000)))
    if reference('zip'):
        subprocess.run(['zip', '-q', '-r', '-P', 'secret', 'zc.zip', 'src'], cwd=d, check=True)
        r = run('unzip', '-q', '-P', 'secret', '-d', 'o_zc', 'zc.zip', cwd=d)
        check(r.returncode == 0 and subprocess.run(['diff', '-r', 'src', 'o_zc/src'], cwd=d).returncode == 0, ('zipcrypto extract', r.stderr))
        r = run('unzip', '-t', '-P', 'bad', 'zc.zip', cwd=d)
        check(r.returncode == 82, ('zipcrypto wrong password', r.returncode))
        r = run('unzip', '-t', 'zc.zip', cwd=d)
        check(r.returncode == 82 and b'password required' in r.stdout, ('zipcrypto without password', r.returncode))
        if reference('unzip'):
            check(subprocess.run(['unzip', '-tqq', '-P', 'secret', 'zc.zip'], cwd=d, capture_output=True).returncode == 0, 'Info-ZIP agrees on the sample')
        subprocess.run(['zip', '-q', '-r', '-s', '100k', 'sp.zip', 'src'], cwd=d, check=True)
        check((d / 'sp.z01').exists(), 'zip -s produced volumes')
    else:
        r = run('zip', '-q', '-r', 'whole.zip', 'src', cwd=d)
        check(r.returncode == 0, ('zip', r.stderr))
        split_zip(d / 'whole.zip', d / 'sp', 100 * 1024)
    if (d / 'sp.zip').exists():
        r = run('unzip', '-q', '-d', 'o_sp', 'sp.zip', cwd=d)
        check(r.returncode == 0 and subprocess.run(['diff', '-r', 'src', 'o_sp/src'], cwd=d).returncode == 0, ('split zip extract', r.stderr))
        r = run('unzip', '-t', 'sp.zip', cwd=d)
        check(r.returncode == 0, ('split zip test', r.stdout[-200:]))
    # archives made by cmdbox zip -P / --aes256 must be readable by the reference tools
    (src / 'empty.txt').write_bytes(b'')
    for opt, name in (([], 'mc.zip'), (['--aes256'], 'm256.zip'), (['--aes128'], 'm128.zip')):
        r = run('zip', '-q', '-r', '-P', 'secret', *opt, name, 'src', cwd=d)
        check(r.returncode == 0, ('zip -P ' + name, r.stderr))
        r = run('unzip', '-q', '-P', 'secret', '-d', 'o_' + name, name, cwd=d)
        check(r.returncode == 0 and subprocess.run(['diff', '-r', 'src', f'o_{name}/src'], cwd=d).returncode == 0, ('roundtrip ' + name, r.stderr))
        if not opt and reference('unzip'):
            check(subprocess.run(['unzip', '-tqq', '-P', 'secret', name], cwd=d, capture_output=True).returncode == 0, 'Info-ZIP reads cmdbox ZipCrypto')
        if opt and shutil.which('7z'):
            check(subprocess.run(['7z', 't', '-psecret', name], cwd=d, capture_output=True).returncode == 0, '7-Zip reads cmdbox ' + name)
    if shutil.which('7z'):
        for method in ('AES256', 'AES128'):
            z = f'aes_{method}.zip'
            subprocess.run(['7z', 'a', '-tzip', f'-mem={method}', '-psecret', z, 'src'], cwd=d, capture_output=True, check=True)
            r = run('unzip', '-q', '-P', 'secret', '-d', 'o_' + z, z, cwd=d)
            check(r.returncode == 0 and subprocess.run(['diff', '-r', 'src', f'o_{z}/src'], cwd=d).returncode == 0, ('winzip ' + method, r.stderr))
            r = run('unzip', '-t', '-P', 'nope', z, cwd=d)
            check(r.returncode == 82, ('winzip wrong password ' + method, r.returncode))


with tempfile.TemporaryDirectory() as tmp:
    build_all(Path(tmp))

if failures:
    for f in failures:
        print('FAIL', f)
    sys.exit(1)
print(f'{checks} encryption / volume checks passed')
