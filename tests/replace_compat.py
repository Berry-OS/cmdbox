# Copyright © 2026 Yuichiro Nakada / Project Berry Linux
# SPDX-License-Identifier: MPL-2.0
"""The commands whose packages cmdbox replaces: what they do against what the real ones did.

replace_compat.py CMDBOX [FILTER]    compare with replace_expected.json
replace_compat.py --record DIR       write it; DIR holds the real programs (Fedora 44)
"""
import json, os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

here = Path(__file__).resolve().parent
record = sys.argv[1] == '--record'
program = os.path.abspath(sys.argv[2 if record else 1])
work = tempfile.mkdtemp()
NAMES = """grep egrep fgrep find xargs gzip gunzip zcat zgrep zegrep zfgrep zcmp zdiff zless zmore zforce znew gzexe
bzip2 bunzip2 bzcat bzgrep bzegrep bzfgrep bzcmp bzdiff bzless bzmore bzip2recover xz unxz xzcat xzdec xzgrep xzegrep
xzfgrep xzcmp xzdiff xzless xzmore zstd zstdcat zstdmt zstdgrep zstdless zip unzip zipinfo zipgrep funzip tar gtar time
curl wget less more cmp diff tree cpio sed""".split()

RECORDED = 1798718400  # 2026-12-31 12:00 UTC

def tree(root):
    os.makedirs(root + '/t/sub/.git'); os.makedirs(root + '/t/empty'); os.makedirs(root + '/t/a b')
    for name, text in {'t/a.c': 'foo\nbar\nfoo bar\n', 't/a.h': 'foo\n', 't/sub/b.c': 'x\nfoo\ny\nz\nw\nfoo\n', 't/sub/.git/c.c': 'foo\n', 't/a b/d.txt': 'foo d\n',
                       't/bin': 'foo\0bar\n', 't/none': '', 'pat': '*.h\n*.txt\n', 'one': 'a x\nb\nc x\nd\ne\nf\ng x\n'}.items():
        with open(f'{root}/{name}', 'w') as f:
            f.write(text)
    os.symlink('../a.c', root + '/t/sub/link'); os.symlink('nowhere', root + '/t/dead'); os.symlink('..', root + '/t/sub/up'); os.symlink('sub', root + '/t/dirlink')
    os.link(root + '/t/a.c', root + '/t/hard'); os.mkfifo(root + '/t/fifo')
    # the day the answers were recorded: dates show in the output of find, zipinfo and tree
    # (folders stay new: some cases ask for those of today)
    for folder, dirs, files in os.walk(root):
        for path in (f'{folder}/{name}' for name in files + dirs):
            if os.path.islink(path) or not os.path.isdir(path):
                os.utime(path, (RECORDED, RECORDED), follow_symlinks=False)
    for name, when in {'t/a.c': 1700000000, 't/a.h': 1600000000, 't/sub/b.c': 1650000000, 't/a b/d.txt': 1500000000}.items():
        os.utime(f'{root}/{name}', (when, when))
    os.chmod(root + '/t/a.h', 0o600)
    with open(root + '/list0', 'wb') as f:
        f.write(b't/sub\0t/a b\0')


# "~" in front: compare sorted lines; "!": an error case.
CASES = r'''
~grep -r foo t
~grep -r foo
~grep -rn --include='*.c' foo t
~grep -r --include='*.c' --include='*.h' foo t
~grep -r --exclude='*.c' foo t
~grep -r --exclude='*.c' --include='a.c' foo t
~grep -r --include='a.c' --exclude='*.c' foo t
~grep -r --exclude-dir=.git foo t
~grep -r --exclude-dir=.git/ --exclude-dir='a b' foo t
~grep -r --exclude-dir=t foo t
~grep -r --exclude-dir=sub foo t/sub t
~grep -r --exclude-from=pat foo t
~grep -R --include=link foo t/a.c t/sub 2>/dev/null
grep foo --exclude='*.h' t/a.c t/a.h
grep foo --exclude='t/*' t/a.c t/a.h
grep foo --include='*.h' t/a.c t/a.h
grep -r foo t/a.c
grep -r foo t/a.c t/a.h
grep -d skip foo t t/a.c
grep -d recurse foo t/empty
grep -D skip foo t/fifo t/a.c
grep -s foo t/missing t/a.c
grep --label=NAME -H foo < t/a.c
grep --label NAME -c foo - t/a.h < t/a.c
grep -l --label=NAME foo < t/a.c
grep --null -l foo t/a.c t/a.h
grep -Z foo t/a.c t/a.h
grep --line-buffered foo t/a.c
grep --byte-offset foo t/a.c
grep -i --no-ignore-case FOO t/a.c
grep --no-ignore-case -i FOO t/a.c
grep --binary-files=text foo t/bin
grep --binary-files=without-match foo t/bin
grep -c --binary-files=binary foo t/bin
grep -U foo t/a.c
grep -T x one
grep -Tn x one
grep -THn x one
grep -TH x one
grep -Tb x one
grep -Tc x one one
grep -Tn -C1 x one
grep -1 x one
grep -n1 x one
grep -01 x one
grep -1 -A0 x one
grep -A0 x one
grep -B1 -A1 x one
grep --context=1 x one
grep --group-separator=XX -A0 x one
grep --no-group-separator -A1 x one
grep --after-context 1 -m1 x one
grep -m0 x one
grep -m-1 -c x one
grep --max=2 x one
grep --count x one
grep --colou=always x one
grep --color=always -Tn x one
grep -F -e x -e c one
grep -e x -f /dev/null one
grep --files-with one one
grep -L x one t/a.c
grep -lL x one t/a.c
grep -hH x one
grep -Hh x one
grep -EF 'a|x' one
grep -FE 'a|x' one
grep x -- one
grep -- -x one
egrep 'a|c' one 2>/dev/null
fgrep 'a|c' one 2>/dev/null
egrep -o '[a-c]' one 2>/dev/null
grep --version | grep -q GNU
!grep
!grep -A y x one
!grep --nosuch x one
!grep -m y x one
!grep --binary-files=no x one
~find t
~find t -name '*.c' -o -name '*.h'
~find t -type f -and -name '*.c'
~find t -type f -a -not -name '*.c'
~find t -newermt '2022-01-01' -type f
~find t -newermt '2020-09-13 12:26:39' ! -newermt '2023-11-14' -type f
~find t -newer t/sub/b.c -type f
~find t -newermm t/sub/b.c -type f
~find t -anewer t/a.h -type f
~find t -samefile t/a.c
~find t -lname '*a.c'
~find t -ilname 'NOW*'
~find t -iwholename '*/SUB/*'
~find t -regex '.*\.\(c\|h\)'
~find t -regex '.*\.(c|h)'
~find t -regex '.*/[a-b]+\.c'
~find t -iregex '.*/B?\.C'
~find t -regextype posix-extended -regex '.*\.(c|h)'
~find t -regextype posix-egrep -regex '.*/a\.[ch]{1}'
~find t -regextype sed -regex '.*\.\(c\|h\)'
~find t -regextype posix-basic -regex '.*/a\.[ch]'
~find t -daystart -mtime +100 -type f
~find t -daystart -mtime 0 -type d
~find t -daystart -mtime -1 -type d
~find t -mtime -1 -type d
~find t -nouser
~find t -fstype proc
~find /proc/self/fdinfo -maxdepth 0 -fstype proc
~find t -xdev -type d
~find t -warn -type d
~find t -nowarn -type d
~find -O3 t -type d
~find -files0-from list0
~find -files0-from list0 -type f
~find t -type f -exec basename {} \;
~find t -type f -execdir echo {} \;
~find t -type f -execdir sh -c 'basename "$PWD"; echo "$1"' - {} \;
~find t -type f -exec echo {} + | tr ' ' '\n'
~find t -maxdepth 1 -type f -execdir echo {} + | tr ' ' '\n'
~find . -maxdepth 0 -execdir echo {} \;
~find t/a.c -execdir echo {} \;
~find t -name a.c -exec false {} +
~find t -name a.c -exec false {} \;
~find t -user root -type d
~find t -user 0 -type d
~find t -perm 600
~find t -perm /u=x -type f
~find t -size -1k
~find t -size +0 -type f
~find t -empty
~find t -depth -type d
~find t -mindepth 1 -maxdepth 1
~find t -path t/sub -prune -o -print
~find -L t -type l
~find -L t/sub 2>/dev/null
~find -H t/dirlink -name '*.c'
~find t -name '*.c' -printf '%f %s %m %p %h %d %y\n'
~find t -type f -printf '%TY-%Tm-%Td %P\n'
find t -name '*.c' -delete; find t | sort
find t/sub -delete; find t | sort
find t -name none -delete -o -name fifo -delete; find t | sort
find t/a.c -okdir echo {} \; </dev/null 2>/dev/null
!find t -name '*.c' -prune -o -delete; find t | sort
!find t -name
!find t -user nosuchuser
!find t -newermt nonsense
!find t -regextype nosuch
!find t -bogus
!find t -a
!find missing
find --version | grep -q GNU
echo a b c | xargs -n1 echo
printf 'a b\nc\n' | xargs -l echo
printf 'a b\nc\n' | xargs -l1 echo
printf 'a b\nc\n' | xargs -L1 echo
gzip -k one; gzip -l one.gz | sed -n 1p; gunzip -c one.gz
gzip one && ls; gunzip one && ls
gzip -c one | gzip -dc
gzip -c one > x; gzip -dc x; gzip -d x; echo $?; ls x
gzip -k one; gzip one.gz; echo $?; gzip -dk one.gz; echo $?
gzip -k one; gzip -dv one.gz < /dev/null; echo $?
gzip t; echo $?
gzip -r t; find t -type f | sort
gzip -S .zz one; ls; gzip -S .zz -d one.zz; cat one
gzip t/a.c; echo $?
gzip -t one; echo $?
gzip -c one > x.tgz; gzip -d x.tgz; cat x.tar
(gzip -c one; echo junk) > x.gz; gzip -dc x.gz; echo $?
(gzip -c one; gzip -c t/a.h) > x.gz; zcat x.gz
(gzip -c one; head -c 512 /dev/zero) > x.gz; zcat x.gz; echo $?
gzip -c one | head -c 20 > x.gz; gzip -dc x.gz; echo $?
gzip nofile; echo $?
gunzip nofile; echo $?
gzip --bogus one
gzip -cdf one
echo old > q; gzip -c one > q.gz; gzip -dN q.gz; echo $?; gzip -df q.gz; cat q
gzip --best --keep --verbose one 2> err; ls one one.gz; wc -l < err
gzip -1n -c one | od -An -tx1 -N10
gzip -c one > x.gz; gzip -lq x.gz | wc -l; gzip -lv x.gz | sed -n '1p;$s/ .*//p'
gzip -h | head -1; gzip --help | sed -n 2p
gzip --synchronous --rsyncable one; zcat one
printf '\037\235\220\141\304\214\041\003\016\010\002' > x.Z; gzip -dc x.Z | od -An -tx1
gzip -k one t/a.h; zgrep x one.gz; echo $?; zgrep foo one.gz t/a.h.gz t/a.c; echo $?
gzip one; zgrep -c x one.gz; zgrep -l x one.gz; zgrep -L x one.gz; echo $?; zgrep -H x one.gz; zgrep -n x one.gz
gzip one; zgrep nothing one.gz; echo $?; zgrep x missing one.gz; echo $?; zgrep -q x one.gz; echo $?
gzip one; zgrep -e x -e d one.gz; zegrep 'a|d' one.gz; zfgrep 'a|d' one.gz; echo $?
gzip one; zgrep -A1 x one.gz; zgrep -A 1 x one.gz; zgrep -m1 x < one.gz; zgrep -i X one.gz; zgrep -v x one.gz
gzip one; zgrep -r x one.gz
zgrep
gzip -c one > 'a b.gz'; zgrep -H x 'a b.gz'
gzip -k one; zcmp one.gz; echo $?; zcmp one one.gz; echo $?; zdiff one.gz; echo $?
gzip -k one; echo more >> one; zdiff one.gz; echo $?; zdiff one.gz one; zcmp -s one.gz; echo $?
gzip -c one > 1.gz; gzip -c pat > 2.gz; zdiff 1.gz 2.gz; echo $?; zdiff missing.gz 1.gz; echo $?; zdiff -u 1.gz 2.gz | tail -n +3
gzip -c one > 1.gz; zcmp - 1.gz < one; echo $?
gzip -k one; zmore one.gz | cat
gzip -k one; zless one.gz | cat
gzip -c one > x; zforce x; ls x*; zforce x.gz one; ls
printf '#!/bin/sh\nexit 7\n' > tt; chmod 755 tt; cp tt t2; gzexe tt 2> /dev/null; ls tt*; gzexe -d tt 2> /dev/null; cmp tt t2; echo $?
printf '#!/bin/sh\necho "got $*"\nexit 3\n' > s1; chmod 755 s1; gzexe s1 2> /dev/null; ./s1 a "b c"; echo $?
printf '\037\235\220\141\304\214\041\003\016\010\002' > x.Z; znew x.Z; ls x*; zcat x.gz | od -An -tx1
bzip2 -k one; bzcat one.bz2; bzgrep x one.bz2; bzcmp one.bz2; echo $?; bzdiff one.bz2; echo $?
bzip2 -k one; bzgrep x one.bz2 t/a.c 2> /dev/null; bzegrep 'a|b' one.bz2 2> /dev/null; bzfgrep x one.bz2 2> /dev/null
bzip2 -k one; bzmore one.bz2 < /dev/null | tail -8
bzip2 -k one; bzip2recover one.bz2 2> /dev/null; ls; bzip2 -dc rec00001one.bz2
xz -k one; xzcat one.xz; xzgrep x one.xz; echo $?; xzcmp one.xz; echo $?; xzdiff one.xz; echo $?; xzdec one.xz; xzdec < one.xz
xz -k one; gzip -k t/a.c -c > g.gz; xzgrep -H foo g.gz one.xz; echo $?; xzegrep 'a|b' one.xz; xzfgrep x one.xz
xz -k one; xzless one.xz | cat; xzmore one.xz < /dev/null | tail -8
zstd -q one; zstdgrep x one.zst; echo $?; zstdgrep foo one.zst t/a.h; zstdless one.zst | cat
zstd -q one; zstdmt -dc one.zst; zstd -dc < one.zst; zstd -t one.zst 2> /dev/null; echo $?
zip -q z.zip one t/a.h; zipgrep x z.zip 2> /dev/null; echo $?; zipgrep foo z.zip 2> /dev/null; zipgrep nothing z.zip 2> /dev/null; echo $?
zip -q z.zip one; funzip z.zip; funzip < z.zip; gzip -c one | funzip
TZ=Asia/Tokyo touch -d '2024-03-05 06:07:08' one t/a.h; zip -qX z.zip one t/a.h; zipinfo -1 z.zip; zipinfo -s z.zip; zipinfo z.zip one; zipinfo -h z.zip; zipinfo -t z.zip; zipinfo -T z.zip one
TZ=Asia/Tokyo touch -d '2024-03-05 06:07:08' one t/empty; zip -qrX z.zip one t/empty; zipinfo -m z.zip; unzip -Z z.zip; unzip -Z1 z.zip; unzip -Zs z.zip one; zipinfo z.zip 'none*'; echo $?
touch -d '2024-03-05' one; zip -q z.zip one; echo new > one; touch -d '2020-01-01' one; unzip -qu z.zip; cat one; echo own > one; unzip -qu z.zip < /dev/null; cat one; rm one; unzip -qf z.zip; ls one
rm t/fifo t/sub/up; zip -r - t/sub t/empty 2> /dev/null > o.zip; zipinfo -1 o.zip; echo data | zip -q s.zip -; unzip -p s.zip
zip -q -n .h:.txt n.zip t/a.h pat; zip -ql l.zip one; unzip -p l.zip | od -c | head -3; unzip -p l.zip > crlf; zip -qll m.zip crlf; unzip -p m.zip | cmp - one; echo $?
zip -r -t 2021-01-01 a.zip t/a.c t/a.h t/sub/b.c; zip -r -tt 01012021 b.zip t/a.c t/a.h t/sub/b.c; echo $?
zip -q z.zip one; echo 'a comment' | zip -z z.zip > /dev/null 2>&1; unzip -z z.zip; zip -T z.zip; echo $?
zip -q z.zip t/a.h; zip -o z.zip; stat -c %Y z.zip; zip -qr z.zip t/sub/b.c; zip -sf z.zip
zip -q z.zip one t/a.h; rm t/a.h; zip -FS z.zip one; echo $?; zipinfo -1 z.zip; zip -FS z.zip one; echo $?
rm t/fifo t/sub/up; zip -q -R r.zip '*.h' '*.txt'; zipinfo -1 r.zip | sort
zip -q r.zip one; zip r.zip pat -O r2.zip; zipinfo -1 r.zip; zipinfo -1 r2.zip; zip r.zip one; zip -v v.zip pat
zip -q x.zip nofile 2> /dev/null; echo $?; zip x.zip; echo $?; zip -q x.zip one; zip -d x.zip nofile; echo $?; zip -d x.zip one; echo $?
zip -q x.zip one pat t/a.h -x 'p*' @ ; zipinfo -1 x.zip; echo 't/*' > ex; zip -qr y.zip one t/a.h pat -x@ex; zipinfo -1 y.zip; zip -qr w.zip one t/a.h pat -i '*.h'; zipinfo -1 w.zip
zip --recurse-paths --quiet x.zip t/sub/b.c t/empty; zipinfo -1 x.zip; zip --junk-paths --quiet y.zip t/a.h; zipinfo -1 y.zip; find t -name '*.h' | zip -q -@ z.zip; zipinfo -1 z.zip
zip -q z.zip one; (echo stub; cat z.zip) > sfx; zip -A sfx > /dev/null; head -1 sfx; unzip -p sfx | cmp - one
zip -q z.zip one pat; head -c 250 z.zip > cut.zip; echo y | zip -FF cut.zip --out fixed.zip > /dev/null 2>&1; echo $?; unzip -p fixed.zip one | cmp - one; echo $?
zip -q -P pw z.zip one; unzip -p -P pw z.zip; unzip -qt -P no z.zip > /dev/null 2>&1; echo $?; zip -q -0 s.zip one; zipinfo -m s.zip one | cut -c 24-45
printf 'a\r\nb\r\n' > Dos; printf 'a\0\r\n' > bin; zip -q z.zip Dos bin; rm Dos bin; unzip -a z.zip > /dev/null; od -c Dos; od -c bin; unzip -aapq z.zip bin | od -c; unzip -L z.zip dos; echo $?; unzip -LLC z.zip dos > /dev/null; ls | sort
zip -q z.zip one pat; echo note | zip -qz z.zip > /dev/null 2>&1; unzip -c z.zip pat; unzip -l z.zip | sed -n 1,2p; unzip -o z.zip | sed 's/ *$//'; unzip -n z.zip; unzip -tq z.zip
rm t/sub/up t/fifo; zip -qr z.zip t; zipinfo -1 z.zip | sort; zip -qry y.zip t; zipinfo -s y.zip | cut -c1-10 | sort
tar -cf x.tar --exclude='*.c' t; tar -tf x.tar | sort
tar -cf x.tar --exclude-vcs t; tar -tf x.tar | sort
touch t/sub/skip; tar -cf x.tar --exclude-tag=skip t; tar -tf x.tar | sort; tar -cf y.tar --exclude-tag-all=skip t; tar -tf y.tar | sort; tar -cf z.tar --exclude-tag-under=skip t; tar -tf z.tar | sort
printf 'Signature: 8a477f597d28d172789f06886806bc55\n' > t/sub/CACHEDIR.TAG; tar -cf x.tar --exclude-caches t; tar -tf x.tar | sort; tar -cf y.tar --exclude-caches-all t; tar -tf y.tar | sort; tar -cf y.tar --exclude-caches-under t; tar -tf y.tar | sort
touch t/x~ t/.#y 't/#z#'; tar -cf x.tar --exclude-backups t; tar -tf x.tar | sort
tar -cf x.tar --ignore-case --exclude='*.C' t; tar -tf x.tar | sort
tar -cf x.tar --ignore-case --exclude='*.C' --no-ignore-case --exclude='*.H' t; tar -tf x.tar | sort
tar -cf x.tar --add-file=one pat; tar -tf x.tar
tar -czf x.tgz one pat; tar -tf x.tgz; tar -xOf x.tgz one | tail -1; tar -df x.tgz; echo $?
gtar --version > /dev/null; echo $?
tar --format=posix --pax-option=delete=atime,delete=ctime -cf x.tar one; tar -tf x.tar
tar -cf x.tar one; tar -tf x.tar -R | head -1; tar -cf y.tar --quoting-style=escape one; tar -tf y.tar
tar -cf x.tar -C t a.c a.h; tar -tf x.tar; mkdir o; tar -xf x.tar -C o --strip-components=0; ls o
tar -cf l.tar -V Label one pat; tar -tf l.tar; tar --test-label -f l.tar; tar --test-label -f l.tar 'Label'; echo $?; tar --test-label -f l.tar x; echo $?; tar -xf l.tar -V 'La*' -O one | tail -1; tar -tf l.tar -V no; echo $?
tar -cf x.tar one pat t/a.h; tar -tf x.tar -K pat; tar -xf x.tar --to-command='echo $TAR_FILENAME $TAR_SIZE $TAR_FILETYPE $TAR_MODE; tail -1'; tar -xf x.tar --to-command='exit 3' one 2> /dev/null; echo $?
tar -cf x.tar one; tar -xf x.tar --backup; ls; tar -xf x.tar --backup=numbered; ls; tar -xvf x.tar --suffix=.old; ls; tar -xf x.tar --backup=bogus; echo $?
time -V > /dev/null 2>&1; echo $?; time -p true 2>&1 | wc -l; time -f '%C %x' false; echo $?
tree -X t; tree --du t | grep -v '\[ .*\]  .*/' | wc -l; tree --filesfirst t; tree --metafirst -s one
echo '*.c' > t/.gitignore; tree --gitignore t; tree --gitfile pat t; tree -D --timefmt %Y t/a.c t | grep a.c
printf 't/a.c\nt/hard\nt/a.h\n' | cpio -o -H newc --reproducible --quiet | md5sum; ls t/* | cpio -oH crc --quiet > c; cpio -i --only-verify-crc --quiet < c; echo $?; cpio -i --to-stdout --quiet '*.h' < c
echo one | cpio -oH newc --quiet > c; echo pat | cpio -oAH newc -F c --quiet; cpio -it --quiet < c; echo one | cpio -oA --quiet; echo $?
printf abcdefgh > w; for o in -s -S -b; do echo w | cpio -oH newc --quiet > c; rm w; cpio -i $o --quiet < c; cat w; echo; printf abcdefgh > w; done
printf 'one\nt/a.c\n' | cpio -o --quiet -H odc -W none -M x | cpio -t --quiet; cpio --bogus; echo $?
~seq 4 | xargs -P2 -n1 --process-slot-var=SLOT sh -c 'test $SLOT -lt 2 && echo ok $1' x; echo a | xargs --show-limits echo
sed -c -i s/a/b/ one; head -1 one
curl --version | head -1 | cut -c1-6; curl --bogus; echo $?
curl -s file://$PWD/one; curl -s file:///nonexist; echo $?
'''


def run(line, path):
    with tempfile.TemporaryDirectory(dir=work) as root:
        tree(root)
        env = {'TERM': 'xterm', 'PATH': path + ':' + os.environ['PATH'], 'LC_ALL': 'C.UTF-8', 'TZ': 'Asia/Tokyo', 'HOME': root}
        if record:
            env['LD_LIBRARY_PATH'] = os.path.join(os.path.dirname(program), 'lib64')
        how = line[0] if line[0] in '~!' else ''
        try:
            p = subprocess.run(['/bin/bash', '-c', line[len(how):]], cwd=root, env=env, capture_output=True, start_new_session=True, timeout=30, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            return ['timeout', '', False]
        out = p.stdout.decode(errors='backslashreplace').replace(root, 'ROOT')
        if how == '~':
            out = '\n'.join(sorted(out.split('\n')))
        # errors: only that there is a message, and the status
        return [p.returncode, out, bool(p.stderr)]


if __name__ == '__main__':
    lines = [l for l in CASES.strip().split('\n') if l]
    bad = 0
    try:
        links = program
        if not record:
            links = work + '/bin'
            os.mkdir(links)
            for n in NAMES:
                os.symlink(program, f'{links}/{n}')
            lines = [l for l in lines if len(sys.argv) < 3 or sys.argv[2] in l]
        with ThreadPoolExecutor(6) as pool:
            results = list(pool.map(lambda l: run(l, links), lines))
        store = here / 'replace_expected.json'
        if record:
            store.write_text(json.dumps(dict(zip(lines, results)), ensure_ascii=False, indent=0) + '\n')
            print(len(lines), 'recorded')
            sys.exit(0)
        expected = json.loads(store.read_text())
        for line, got in zip(lines, results):
            if got != expected[line]:
                bad += 1
                print(f'### {line}\n  want {expected[line]}\n  got  {got}')
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(f'replace: {len(lines) - bad}/{len(lines)} agree')
    sys.exit(bad > 0)
