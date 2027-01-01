#!/usr/bin/env python3
"""blkid, lsblk and findmnt of cmdbox against those of util-linux: same output and exit code.

usage: blk_compat.py <cmdbox> [util-linux bin dir]
Only reads the devices of this computer; the file systems are made in image files (whatever mkfs tools exist).
"""
import itertools, os, shutil, subprocess, sys, tempfile

box = os.path.abspath(sys.argv[1])
refdir = sys.argv[2] if len(sys.argv) > 2 else '/usr/bin'
work = tempfile.mkdtemp(prefix='blkcompat', dir='/dev/shm' if os.path.isdir('/dev/shm') else None)
start = os.getcwd()
os.chdir(work)
fail = total = 0


def run(cmd, lang):
    env = dict(os.environ, LC_ALL=lang, COLUMNS='400', BLKID_FILE='/dev/null')
    p = subprocess.run(cmd, capture_output=True, stdin=subprocess.DEVNULL, env=env, timeout=30)
    return p.returncode, p.stdout, p.stderr


def check(tool, *args, lang='C.UTF-8', sort=False):
    global fail, total
    if os.environ.get('ONLY') and os.environ['ONLY'] not in ' '.join((tool, *args)):
        return
    ref = os.path.join(refdir, tool)
    total += 1
    for _ in range(3):  # free space and mounts may change between the two runs
        a, b = run([ref, *args], lang), run([box, tool, *args], lang)
        a = (a[0], a[1], a[2].replace(ref.encode(), tool.encode()))
        if sort:
            a, b = ((x[0], sorted(x[1].splitlines()), x[2]) for x in (a, b))
        if a == b:
            return
    fail += 1
    print('FAIL', tool, *args, '' if lang == 'C.UTF-8' else lang, 'rc', a[0], b[0])
    if fail <= int(os.environ.get('SHOW', '15')):
        for x, y in zip(a[1:], b[1:]):
            x, y = (z if isinstance(z, list) else z.splitlines() for z in (x, y))
            n = 0
            for l, m in itertools.zip_longest(x, y):
                if l != m and n < 4:
                    n += 1
                    print('   ref:', l, '\n   new:', m)


def image(name, size, *cmd, before=()):
    with open(name, 'wb') as f:
        f.truncate(size)
    if cmd and (not shutil.which(cmd[0]) or subprocess.run([*cmd, name], capture_output=True).returncode):
        os.unlink(name)
        print('skipped:', *cmd)
        return []
    return [name]


M = 1 << 20
images = []
images += image('fat12', 4 * M, 'mkfs.vfat', '-F', '12', '-n', 'TWELVE')
images += image('fat16', 30 * M, 'mkfs.vfat', '-F', '16', '-n', 'LBL 16')
images += image('fat32', 100 * M, 'mkfs.vfat', '-F', '32', '-n', 'A & B')
images += image('fat32none', 100 * M, 'mkfs.vfat', '-F', '32')
images += image('fat4k', 300 * M, 'mkfs.vfat', '-S', '4096', '-n', 'BIG')
images += image('ext2', 20 * M, 'mke2fs', '-q', '-t', 'ext2', '-L', 'a "quoted" $name')
images += image('ext4', 20 * M, 'mke2fs', '-q', '-t', 'ext4', '-L', 'with space')
images += image('ext4b', 80 * M, 'mke2fs', '-q', '-t', 'ext4', '-b', '4096', '-L', '日本語')
images += image('xfs', 400 * M, 'mkfs.xfs', '-q', '-L', 'X1')
images += image('btrfs', 200 * M, 'mkfs.btrfs', '-q', '-L', 'B1')
images += image('exfat', 20 * M, 'mkfs.exfat', '-L', '写真 EX')
images += image('ntfs', 20 * M, 'mkntfs', '-q', '-F', '-L', 'NTの名前')
images += image('swap', 10 * M, 'mkswap', '-L', 'SW')
images += image('f2fs', 100 * M, 'mkfs.f2fs', '-q', '-l', 'F2')
images += image('luks1', 20 * M, 'sh', '-c', 'echo x | cryptsetup -q luksFormat --type luks1 --iter-time 10 "$0"')
images += image('luks2', 20 * M, 'sh', '-c', 'echo x | cryptsetup -q luksFormat --type luks2 --label L2 --pbkdf pbkdf2 --iter-time 10 "$0"')
images += image('empty', M)
images += image('tiny', 100)
images += image('zero', 0)
os.mkdir('d')
open('d/file', 'w').write('x' * 5000)
for name, cmd in {'squash': ['mksquashfs', 'd', 'squash', '-quiet', '-noappend'],
                  'squashz': ['mksquashfs', 'd', 'squashz', '-quiet', '-noappend', '-comp', 'zstd'],
                  'iso': ['xorrisofs', '-quiet', '-V', 'PLAIN', '-o', 'iso', 'd'],
                  'isoj': ['xorrisofs', '-quiet', '-J', '-V', 'Joliet name', '-A', 'an app', '-publisher', 'me', '-o', 'isoj', 'd'],
                  'erofs': ['mkfs.erofs', '-LER', 'erofs', 'd']}.items():
    if shutil.which(cmd[0]) and not subprocess.run(cmd, capture_output=True).returncode:
        images.append(name)
    else:
        print('skipped:', *cmd)
for name, script in {'gpt': 'label: gpt\nsize=10M,type=uefi,name="EFI System"\nsize=5M\n',
                     'dos': 'label: dos\nsize=10M,type=83,bootable\nsize=20M,type=5\nsize=4M\nsize=4M\n'}.items():
    image(name, 50 * M)
    if shutil.which('sfdisk') and not subprocess.run(['sfdisk', '-q', name], input=script.encode(), capture_output=True).returncode:
        images.append(name)

for i in images:
    check('blkid', '-p', i)
    check('blkid', i)
    for o in ('value', 'export', 'device', 'json', 'full', 'udev'):
        check('blkid', '-p', '-o', o, i)
    check('blkid', '-o', 'export', i)
    check('blkid', '-p', '-s', 'TYPE', '-o', 'value', i)
    check('blkid', '-p', '-d', i)
    check('blkid', '-s', 'LABEL', '-s', 'UUID', i)
check('blkid', '-p', *images)
check('blkid', '-p', '-o', 'export', *images)
with open('shifted', 'wb') as f:
    f.write(b'\0' * 65536 + open('fat16', 'rb').read())
check('blkid', '-p', '-O', '65536', 'shifted')
check('blkid', '-p', '--offset', '64KiB', '-s', 'TYPE', '-o', 'value', 'shifted')
check('blkid', 'nothere')
check('blkid', '-p', 'nothere')
check('blkid', '-p')
check('blkid', '-o', 'bogus', 'ext4')
check('blkid', '-L', 'no such label')
check('blkid', '-U', 'no-such-uuid')
check('blkid', '-t', 'TYPE=ext4', 'ext4')
check('blkid', '-t', 'TYPE=ext4', 'fat16')
check('blkid', '-t', 'TYPE', 'fat16')

# the devices of this computer
devs = subprocess.run([os.path.join(refdir, 'lsblk'), '-nro', 'PATH,TYPE'], capture_output=True, text=True).stdout.split('\n')
parts = [l.split()[0] for l in devs if l.endswith(' part')]
disks = [l.split()[0] for l in devs if l.endswith(' disk')]
if os.geteuid() == 0:
    for d in disks + parts:
        check('blkid', '-p', d)
        check('blkid', d)
        check('blkid', '-p', '-o', 'udev', d)
        for t in ('TYPE', 'PART_ENTRY_TYPE', 'PART_ENTRY_UUID', 'UUID'):
            check('blkid', '-p', '-s', t, '-o', 'value', d)
    for p in parts:
        r = subprocess.run([os.path.join(refdir, 'blkid'), '-p', '-s', 'UUID', '-o', 'value', p], capture_output=True, text=True).stdout.strip()
        if r:
            check('blkid', '-U', r)
            check('blkid', '-t', 'UUID=' + r, '-o', 'device')
for a in ([], ['-a'], ['-A'], ['-o', 'NAME,FSTYPE,LABEL,UUID,FSAVAIL,FSUSE%,MOUNTPOINTS'], ['-p'], ['-l'], ['-b'], ['-d'], ['-n'], ['-i'], ['-r'], ['-P'], ['-J'], ['-T'], ['-y', '-P'], ['-y', '-r'], ['-I', '8'], ['-e', '8'], ['-e', '7,11'],
          ['-nro', 'MOUNTPOINT'], ['-nro', 'NAME,MOUNTPOINT'], ['-o', 'NAME,SIZE,FSTYPE,LABEL'], ['-dnro', 'NAME,PKNAME'], ['-nlo', 'NAME,PKNAME,PATH,KNAME'], ['-Jb'], ['-lp'], ['-dp'], ['-Jl'], ['-Jp'],
          ['-o', 'SIZE,NAME'], ['-o', 'SIZE,TYPE'], ['-o', '+PARTUUID,PARTTYPE'], ['-no', 'PARTLABEL,PARTN,PARTFLAGS,START'], ['-o', 'NAME,PTTYPE'],
          ['-o', 'NAME,RO,RM,ROTA,HOTPLUG,LOG-SEC,PHY-SEC,TRAN,STATE'], ['-o', 'NAME,MODEL,VENDOR,REV,SERIAL'], ['-do', 'NAME,MODEL,SERIAL,SIZE'], ['-J', '-o', 'NAME,ROTA,PARTN,START,LOG-SEC,HOTPLUG'], ['-dJ', '-o', 'NAME,MODEL'],
          ['-o', 'NAME,FSSIZE,FSUSED,FSAVAIL,FSUSE%'], ['-o', 'name,maj:min'], ['-o', 'NAME,MAJ,MIN'], ['-o', 'BOGUS'], ['/dev/nonexist'], ['/dev/null'], ['--bogus']):
    # by default util-linux asks udev, which may have missed the last change of a device; cmdbox always reads the device
    check('lsblk', *a, *([] if 'MODEL' in str(a) else ['--properties-by', 'blkid']))
check('lsblk', lang='C')
for d in disks + parts:
    check('lsblk', d)
    check('lsblk', '-dnro', 'PKNAME', d)
    check('lsblk', '-nro', 'NAME,MOUNTPOINT', d)
    check('lsblk', '-J', d)
# -f and PTUUID need udev here; only where it knows the device
for p in parts:
    st = os.stat(p).st_rdev
    try:
        known = 'ID_FS_TYPE' in open('/run/udev/data/b%d:%d' % (os.major(st), os.minor(st))).read()
    except OSError:
        known = False
    if known:
        for a in ('-f', '-Jf', '-Pf', '-rf', '-fb'):
            check('lsblk', a, p)
        check('lsblk', '-o', 'NAME,PTTYPE,PTUUID,PARTN', p)
if disks:
    check('lsblk', disks[0], '/dev/nonexist')

for a in ([], ['-l'], ['-r'], ['-P'], ['-J'], ['-a'], ['-n'], ['-v'], ['-u'], ['-J', '-l'], ['--real'], ['--pseudo'], ['-A'], ['-f'], ['-i', '-t', 'tmpfs'], ['-y', '-P'], ['--tree', '-t', 'tmpfs'],
          ['-o', 'TARGET,SIZE,USED,AVAIL,USE%'], ['-o', 'SOURCE,TARGET'], ['-o', 'ID,PARENT,MAJ:MIN,FSROOT,PROPAGATION,TARGET'], ['-o', 'VFS-OPTIONS,FS-OPTIONS'], ['-Jo', 'TARGET,ID,SIZE'], ['-bo', 'TARGET,SIZE'],
          ['-o', 'TARGET,UUID,LABEL,PARTUUID,PARTLABEL'], ['-o', '+UUID'], ['-D'], ['-D', '-b', '-t', 'ext4,vfat'], ['-t', 'proc'], ['-t', 'noproc,tmpfs'], ['-t', 'tmpfs,proc', '-J'], ['-O', 'ro'], ['-O', 'noexec,nosuid'],
          ['/'], ['/proc'], ['proc'], ['-R', '/'], ['-R', '/sys'], ['-R', '-J', '/sys'], ['-nro', 'SOURCE', '-T', '/'], ['-nro', 'TARGET', '-T', work], ['-nro', 'TARGET', '-T', '/usr/bin/../lib'], ['-T', '/no/such'], ['-M', '/'], ['-M', '/usr'],
          ['/nothere'], ['-S', '/dev/nonexist'], ['-o', 'BOGUS'], ['-t', 'nofs'], ['--bogus'], ['tmpfs', '/run'], ['-s'], ['-s', '/'], ['-s', '-o', 'SOURCE,TARGET'], ['-s', '-J']):
    check('findmnt', *a)
check('findmnt', lang='C')
for p in parts:
    check('findmnt', '-nro', 'TARGET', '-S', p)
    check('findmnt', p)

# one file system in several places, in a mount namespace of its own
if '--inside' not in sys.argv and os.geteuid() == 0:
    script = '''mount --bind / "$1" && mkdir -p "$1/tmp" && mount -t tmpfs over "$1/tmp" && mount -t tmpfs again "$1/tmp" && mount --bind "$1/usr" "$1/usr" && exec "$2" -I "$3" "$4" "$5" --inside'''
    os.mkdir('two')
    p = subprocess.run(['unshare', '-m', 'sh', '-c', script, 'sh', work + '/two', sys.executable, os.path.abspath(__file__) if os.path.isabs(__file__) else os.path.join(start, __file__), box, refdir], capture_output=True, text=True)
    print('with more mounts:', p.stdout + p.stderr, end='')
    fail += p.returncode != 0
    total += 1

os.chdir('/')
shutil.rmtree(work)
print('blk_compat: %d of %d the same' % (total - fail, total))
sys.exit(fail != 0)
