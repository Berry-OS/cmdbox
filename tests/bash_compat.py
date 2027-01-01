"""Bash-extension conformance: runs each script through `cmdbox sh`, `cmdbox bash` and `bash` and compares
stdout and exit status (stderr wording differs by design).
Without the real bash, with its recorded results (bash_reference.py).
usage: bash_compat.py <cmdbox>"""
import os, shutil, subprocess, sys, tempfile
from pathlib import Path
sys.dont_write_bytecode = True
from bash_reference import Reference

binary = str(Path(sys.argv[1]).resolve())
ref = Reference('bash_compat')

cases = [
# brace expansion
'echo {a,b,c}', 'echo {1..5}', 'echo a{x,y}b', 'echo {a,b}{1,2}', 'echo {01..05}', 'echo {a..e}',
'echo {10..1..3}', 'echo {a,{b,c},d}', 'echo "{a,b}"', 'echo {a}', 'echo \\{a,b\\}', 'x=1; echo {$x,2}',
'echo {,a}', 'echo a{b,c}d{e,f}', 'echo {-3..3}',
# [[ ]]
'[[ abc == a* ]] && echo yes', '[[ -n x && -z "" ]] && echo yes', '[[ abc =~ b ]] && echo re',
'[[ abc =~ ^a.c$ ]] && echo re2', '[[ a < b ]] && echo lt', '[[ 3 -gt 2 ]] && echo gt',
'[[ ! -e /nonexistent ]] && echo ne', '[[ -d /tmp && ( -w /tmp || -r /tmp ) ]] && echo ok',
'x=a; [[ $x == "a" ]] && echo q', '[[ "a b" == a\\ b ]] && echo sp', '[[ x != y ]]; echo $?',
'[[ foo ]]; echo $?', '[[ "" ]]; echo $?', '[[ a == a || b == c ]] && echo or',
'[[ ab =~ (a)(b) ]] && echo m', '[[ foo123 =~ ([a-z]+)([0-9]+) ]]; echo ${BASH_REMATCH[0]} ${BASH_REMATCH[1]} ${BASH_REMATCH[2]}',
# arithmetic
'(( 3 > 2 )) && echo yes', '(( 0 )); echo $?', 'x=3; (( x += 2 )); echo $x',
'for ((i=0;i<3;i++)); do echo $i; done', 'for ((;;)); do echo once; break; done',
'for ((i=0,j=5;i<j;i+=2)); do echo $i; done', 'i=0; echo $((i++)) $i', 'i=5; echo $((++i)) $i',
'i=5; echo $((i--)) $i', 'echo $((0x1f)) $((017)) $((2#101))', 'echo $(( 64#a ))',
'x=3; echo $((x++ + ++x))', 'echo $((1?2:3)) $((0?2:3))', 'echo $((2**3**2))',
# arithmetic on array elements, operands that must not be evaluated, slices, read -n in characters
'a=(5 6); ((a[1]++)); ((++a[0])); ((a[7]+=3)); ((a[-1]--)); echo "${!a[@]}|${a[@]}"',
'declare -A h; k=x; ((h[$k]++)); ((h[$k]+=4)); ((h[lit]--)); echo ${h[x]} ${h[lit]}',
'i=0; a=(0 0 0); ((a[i++]+=7)); ((a[i++]=i)); ((a[i++]++)); echo "$i ${a[@]}"',
'x=5; ((x[0]++)); echo $x "${!x[@]}"',
'((0 && (q=1))); ((1 || (r=1))); echo "[$q$r]"; ((0 ? w++ : v++)); echo "[$w$v]"; echo $((1 || 1/0)) $((0 && 1/0))',
'readonly r=1; ((r=2)); echo $? $r',
'x=1; ((x+=x=5)); echo $x',
'a=([2]=x [5]=y [9]=z); for s in 0 2 3 -1 -5 -20 10; do echo "$s:${a[@]:s}:${a[@]:s:1}"; done',
'set -- a b c; echo "${@:2:1}" "${@: -2}" "${@:4}" "${@: -9}."',
'x=hello; echo "${x[@]:1:3}" "${x: -9}." "${x[*]: -2}"',
'export LC_ALL=C.UTF-8; printf "あいう\\n" | { read -n2 a; read b; echo "$a,$b"; }',
'export LC_ALL=C.UTF-8; printf "é😀\\nz" | { read -N4 a; echo "$a"; }',
'export LC_ALL=C; printf "あいう" | { read -n3 a; echo "$a"; }',
"printf 'a\\\\bcd' | { read -N2 a; read b; echo $a,$b; }",
# characters in parameter expansion, set -e and ERR
'export LC_ALL=C.UTF-8; x=あいう; echo ${#x} [${x:1:1}] [${x: -1}] [${x:1:-1}] [${x:0:2}] [${x:3}.]',
'export LC_ALL=C.UTF-8; x=あいうあ; echo [${x#?}] [${x%?}] [${x##??}] [${x%%??}] [${x/?/x}] [${x//?/x}] [${x//[!い]/-}] [${x/#あ/z}] [${x/%あ/z}]',
'export LC_ALL=C.UTF-8; x=éa; echo ${x^} ${x^^}; y=ÀB; echo ${y,} ${y,,}',
'export LC_ALL=C; x=あ; echo ${#x} ${#x}; echo "${x:1:2}" | od -An -tx1',
'readonly r=1; for r in a; do echo x; done; echo "$?"',
'set -e; ((0)) || echo or; if ((0)); then :; fi; ((0)); echo no', 'set -e; [[ a = b ]]; echo no', 'x=; echo ${x/*/y} ${x//#/z}.',
'trap "echo E" ERR; f(){ false; ((0)); echo i; }; f; f(){ trap "echo F" ERR; false; echo i; }; f; false', 'set -E; trap "echo E" ERR; f(){ false; echo i; }; f; (false; :)',
# word splitting, "$@" where there is only one word, read
'set -- a b; x="$@"; echo "[$x]"; x=$@; echo "[$x]"; a=(p "" q); x="${a[@]}"; echo "[$x]"; cat <<< "-$@-"; case "$@" in "a b") echo y;; esac',
'IFS=:; set -- 1 "" 2:3 4; printf "<%s>" $*; echo; printf "<%s>" a$@b; echo; x=$*; echo "$x"; x=$@; echo "$x"; IFS=; printf "<%s>" $*; echo; x=$*; echo "$x"',
'set -- ab cb; echo "${@^}" "${*^^}" ${@%b} "${*#a}" ${@/b/x}; printf "<%s>" "${@#ab}" "${@~}"; echo; set -- ""; echo "${@:-d}"; set -- "" ""; printf "<%s>" "${@:-d}"',
# what is written in the word of ${x:+word} and ${x:-word} is split too, except where it is quoted
'p(){ printf "<%s>" "$@"; echo; }; set -- a "x y"; u="m  n"; p ${2:+-p "$2"} ${2:+pre"$2"post t} ${9:-"q r" s} A${2:+ -p "$2" }B; p ${2:+"" x} ${2:+a\\ b c} ${2:+"*" "$u" $u}; p "${2:+-p $2}" ${9:+x "y"}',
'p(){ printf "<%s>" "$@"; echo; }; w="a:b c"; IFS=:; p ${w:+a:b "c:d":e f} ${w:+$w "$w"} ${z:-:x::y:}; IFS=; p ${w:+a b "c d"}; unset IFS; p ${w:+$(echo 1 2) "$(echo 3 4)"} ${w:+/et[c] "/et[c]"}',
'p(){ printf "<%s>" "$@"; echo; }; set -- a "x y"; x=${2:+a "b  c"  d}; p "$x"; for i in ${2:+-p "$2"}; do p "$i"; done; b=(${2:+-p "$2"}); p "${b[@]}"; p ${@:+-n "$@"}; p ${nn:=a "b c" d}; [[ ${2:+a  b} == "a  b" ]] && echo same',
'x=aBc; echo ${x~} ${x~~} ${x~~[a-z]}; q=(aB cD); echo "${q[@]~~}"',
'export LC_ALL=C.UTF-8; IFS=、; x="a、b、、c。あ"; printf "<%s>" $x; echo; set -- 1 2; echo "$*"; IFS=、 read p q r <<< "い、ろ、は、に"; echo "$p|$q|$r"; x=éa; echo "${x~}"',
'for s in a: a:b: a:b:: :a : "" "a : b " "a\\:b:"; do for i in : " :" " "; do IFS=$i read p <<< "$s"; IFS=$i read p2 q <<< "$s"; IFS=$i read -a z <<< "$s"; echo "[$p][$p2][$q]${#z[@]}"; done; done',
'readonly r=1; read r <<< x; echo $?; read p r q <<< "x y z"; echo "$? $p $r $q"',
'f(){ local x=$1 y=$(echo a b) z="$@"; echo "[$x][$y][$z]"; export e=$1 g=*; echo "[$e][$g]"; readonly r=$1; echo "[$r]"; declare "q=$1"; echo "[$q]"; v="h=1 i=2"; export $v; echo "$h$i"; export k=~ l=a:~; [ "$k $l" = "$HOME a:$HOME" ]; echo $?; }; f "p  q r" s',
'y=; echo "${y:-"a  b"}" "${y:-"\'c\'"}" "${y:-a"b"c}" "${y:-\\"}" ${y:-"a  b"} "${n-"${n-"d  x"}"}" "${n-"$(echo "a  b")"}" "${n-"}"}"; cat <<X\n${y:-"a b"} "${y:-"c"}" "x"\nX\n',
'printf "<%s>" "${@:+"$@"}" "${1+"$@"}"; set -- a "b  c"; printf "<%s>" "${@:+"$@"}" "${1+"$@"}" ${1+"$@"}; x="${1+"$@"}"; echo "[$x]"',
'IFS=:; a=(ab cd); set -- ab cd; x="${a[@]^^}"; echo "[$x]"; x="${@:1}"; echo "[$x]"; x="${!a[@]}"; echo "[$x]"; x="$@"; echo "[$x]"; x=${a[@]^^}; echo "[$x]"; cat <<< "${@#a}"; case "${a[@]^^}" in "AB CD") echo y;; esac; ab=1; x=${!a@}; echo "[$x]"',
'IFS=": "; p(){ printf "<%s>" "$@"; echo; }; for s in " :b" " ::b" ":b" "a :b" " : b"; do for t in c " :c" ""; do set -- "$s" "$t"; x=" :"; p $*; p $@; p $x$*; p k$*; p ${*:1}; p $s; y=; p ${y:-$*}; done; done',
'export LC_ALL=C.UTF-8; for o in -n1 -n2 -N1 -N2; do for s in "\\355\\240\\200b" "\\365bc" "\\370\\200\\200\\200\\200b" "\\340\\200\\200b" "\\303" "\\364\\220a"; do printf "$s" | { read $o -r x; echo $?; printf %s "$x" | od -An -tx1; od -An -tx1; }; done; done',
'declare a[1]=x b[2]; echo "${!a[@]}"; f(){ local a[3]="p q"; echo "${a[3]}" ${!a[@]}; }; f; declare a[1]+=yy; echo ${a[1]} ${!a[@]}; declare -i i[2]=3+4; echo ${i[2]}; declare -A m; declare "m[k=1]=v w"; echo "${m[k=1]}"; declare -i n=2; declare n+=3; echo $n',
'n(){ printf \'%s \' $#; }; a=(); y=; unset q\nn "${@:+"$@"}"; n "${1+"$@"}"; n "${1+x}"; n "${@+x}"; n "${@:+x}"; n "${@-"$@"}"; n "${q-"$@"}"; n "${q-$@}"; n ${q-"$@"}; n "${q:-${a[@]}}"; n "${a[@]+"${a[@]}"}"; n "${a[@]:+x}"; n "${a[@]-}"; n "${*+x}"; n "${*:+x}"; n "$q${@+x}"; n "a${@+x}"; n "${q-"${a[@]}"}"; n "${a[*]+x}"; n "${a[0]+x}"; n "${@-}"; n "${q+x}$@"; n "${*-$@}"; echo',
'n(){ printf \'%s \' $#; }; y=; unset q; a=()\nn "$q$@"; n "$y$@"; n "$@$y"; n "$@$q"; n "${y}$@"; n "$(:)$@"; n "$y${@+x}"; n "$q${a[@]}"; n ""$@; n "$@"""; n """$@"; n "$@""$@"; n "$y""$@"; n "$@""$y"; n "$y$y"; n "$@$@"; n "${y:-}$@"; n "`:`$@"; n "$*$@"; n $y"$@"; n "${y#a}$@"; n "$((1))$@"; n "${#a[@]}$@"; n "${@+x}$y"; echo',
'export LC_ALL=C.UTF-8; printf "\\\\303\\\\\\\\n\\\\343\\\\201\\\\\\\\\\\\\\\\b\\\\\\\\c\\\\n" | { read a; printf %s "$a" | od -An -tx1; }',
# redirections / pipes / keywords
'cat <<< hi', 'x=v; cat <<< "$x and more"', 'echo out &>/dev/null; echo done',
'ls /nonexistent_dir_xyz 2>&1 | wc -l', 'ls /nonexistent_dir_xyz |& wc -l',
'function f { echo in f; }; f', 'function g() { echo g; }; g',
'case a in a) echo 1;& b) echo 2;;& c) echo 3;; *) echo 4;; esac',
# parameter expansion
'x=hello; echo ${x^^} ${x^} ${x,,}', 'x=HELLO; echo ${x,,} ${x,}', 'a=foo; b=a; echo ${!b}',
'x=foo.bar.baz; echo ${x//./-} ${x/#foo/X} ${x/%baz/Z}', 'x=abc; x+=def; echo $x', 'n=1; n+=2; echo $n',
'f(){ echo "${@:2}"; }; f a b c', 'set -- a b c d; echo "${@:2:2}" ${*:3}',
# arrays
'a=(1 2 3); echo ${a[1]} ${a[@]} ${#a[@]}', 'a=(x "y z" w); for i in "${a[@]}"; do echo "[$i]"; done',
'a=(x "y z" w); echo "${a[*]}"', 'a=(1 2); a+=(3 4); echo ${a[@]}', 'a[5]=x; a[2]=y; echo ${!a[@]} ${a[@]}',
'a=(a b c d); echo ${a[@]:1:2}', 'a=(a b c d); echo ${a[-1]}', 'a=(a b c); unset a[1]; echo ${a[@]} ${#a[@]}',
'a=(p q); b="a[1]"; echo ${!b}', 'a=(1 2 3); echo $a ${#a}', 'a=(1 2 3); i=1; echo ${a[i]} ${a[$i+1]}',
'a=(1 2 3); echo $((a[1]+a[2]))', 'a=(1 2 3); ((a[0]+=5)); echo ${a[0]}', 'a=(one two); echo "${a[@]/o/0}"',
'a=("1 2" 3); b=("${a[@]}"); echo ${#b[@]}', 'a=([2]=x [5]=y z); echo ${!a[@]}', 'x=(); echo ${#x[@]}',
'a=(1 2 3); a[1+1]=x; echo ${a[@]}', 'x=(a b); x[1]+=z; echo ${x[@]}', 'echo a[1 2]',
'declare -A m; m[k]=v; m[j]=w; echo ${m[k]} ${#m[@]}', 'declare -A a; a[x y]=1; for k in "${!a[@]}"; do echo "[$k]"; done',
# declare family
'declare -A m=([k]=v [j]="w x"); declare -p m', 'declare -a a=(1 2 "3 4"); declare -p a',
'declare -irx n=1; declare -p n', 'declare -i n=3+4; echo $n; n+=2; echo $n',
'declare -u x=abc; echo $x; declare -l y=ABC; echo $y',
'f(){ local a=1 b; declare c=3; echo $a $c; }; f; echo ${a-unset}',
'f(){ local -a arr=(1 2); echo ${arr[@]}; }; f; echo ${#arr[@]}',
's="a\\"b"; declare -p s', 'x=1; declare -p x', 'a=(1 2 3); declare -p a',
# builtins
'mapfile -t L <<< $\'a\\nb\\nc\'; echo ${#L[@]} ${L[1]}', 'printf "x\\ny\\n" | { mapfile -t A; echo ${A[@]}; }',
'read -a arr <<< "a b c"; echo ${#arr[@]} ${arr[2]}', 'IFS=: read -r a b <<< "x:y"; echo $a $b',
'printf -v v "%05d" 42; echo $v', 'printf -v "arr[2]" "%s" hi; echo ${arr[2]}',
'read -d "," x <<< "ab,cd"; echo $x', 'read -n 2 x <<< "abcd"; echo $x',
'false | true | false; echo ${PIPESTATUS[@]}', 'true; false; echo ${PIPESTATUS[0]}',
'type -t ls cd if nonex; echo $?', 'f(){ :; }; type -t f',
'shopt -s nullglob; echo /nonexistent_xx*; shopt -u nullglob; echo /nonexistent_xx*',
'shopt -q nullglob; echo $?; shopt nullglob', 'shopt -p nullglob dotglob',
'cd /tmp; pushd /usr >/dev/null; pushd /etc >/dev/null; dirs; popd >/dev/null; dirs -p; pwd',
'cd /tmp; pushd /usr; popd', 'echo $UID $EUID; echo $((SECONDS<2))',
# process substitution, extglob, select, time, misc
'diff <(echo a) <(echo a) && echo same', 'cat <(echo x) <(echo y)',
'while read l; do echo "got $l"; done < <(printf "1\\n2\\n")', 'echo hi > >(cat); sleep 0.1',
'for f in <(echo z); do cat $f; done',
'shopt -s extglob\n[[ abc == @(abc|x) ]] && echo m1; [[ abd == !(abc) ]] && echo m2; [[ aaa == +(a) ]] && echo m3; [[ "" == *(a) ]] && echo m4; [[ b == ?(a)b ]] && echo m5',
'[[ abc == @(abc|x) ]] && echo m1; [[ abc == !(abc) ]] || echo m2',
'shopt -s extglob\ncase foo.txt in *.@(txt|md)) echo doc;; esac',
'shopt -s extglob\nx=foobar; echo ${x#@(foo|x)}; echo ${x/@(oo|ar)/_}',
'cd /tmp; rm -rf eg_t; mkdir eg_t; cd eg_t; touch a.c b.c c.h d.txt\nshopt -s extglob\necho *.@(c|h); echo !(*.c); echo +(a|b).c; echo ?(a).c; cd ..; rm -rf eg_t',
'PS3="pick: "; select x in a b c; do echo "got $x ($REPLY)"; break; done <<< "2"',
'time true; echo $?', 'x=$(</etc/hostname); echo ${#x} | grep -c "^[0-9]*$"',
'f(){ echo ${FUNCNAME[0]} ${#FUNCNAME[@]}; }; f', 'g(){ f; }; f(){ echo "${FUNCNAME[@]}"; }; g',
'declare -n r=v; v=5; echo $r; r=7; echo $v', 'f(){ local -n p=$1; p=changed; }; z=1; f z; echo $z',
'a=(1 2 3); declare -n r=a; echo ${r[1]} ${#r[@]}; r[1]=9; echo ${a[@]}',
'exec {fd}>"$TMPDIR_T/o.txt"; echo hi >&$fd; exec {fd}>&-; cat "$TMPDIR_T/o.txt"',
'sleep 0.1 & sleep 0.05 & wait -n; echo done', 'f(){ trap "echo ret" RETURN; echo in; }; f',
'trap "echo x" EXIT; trap -p EXIT', 'printf "%q\\n" "a b" "" "x\\ty" "a\\\'b"', 'printf "%(%Y)T\\n" 0',
'builtin echo hi; builtin cd /; pwd', 'shopt -s lastpipe; echo a | read v; echo $v', 'echo a | read v; echo "[$v]"',
'shopt -s lastpipe; printf "1\\n2\\n" | while read l; do n=$l; done; echo $n',
'echo "${arr[@]:-none}"', 'arr=(); echo "${arr[@]:-none}"; arr=(x); echo "${arr[@]:-none}" "${arr[@]:+yes}"',
'a=(1 2 3); echo ${a[@]: -1} ${a[@]:1}',
]

failures = []


def run(argv, c):
    with tempfile.TemporaryDirectory() as d:
        try:
            r = subprocess.run(argv + ['-c', c], capture_output=True, timeout=10, input=b'', cwd=d,
                               env={**os.environ, 'LC_ALL': 'C', 'TMPDIR_T': d})
        except subprocess.TimeoutExpired:
            return 'TIMEOUT', None
        return r.stdout.replace(d.encode(), b'@D'), r.returncode


for c in cases:
    want = ref.want(c, lambda: run([ref.real], c))
    if want is None:
        continue
    for name in 'sh', 'bash':
        got = run([binary, name], c)
        if got != want:
            failures.append((name, c, want, got))
if failures:
    for f in failures[:20]:
        print('FAIL', f)
    sys.exit(1)
print(f'{len(cases) - ref.skipped} bash extension checks passed' + ref.done())
