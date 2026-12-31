prog=${0##*/}
# how to unpack: by the name of the file, else with the program of the family; plain files pass
case $prog in bz*) own='bzip2 -cdfq' ;; xz* | lz*) own='xz -cdfq' ;; zst*) own='zstd -cdfq' ;; *) own='gzip -cdfq' ;; esac
dec() {
    case $1 in
    -) $own ;;
    *.gz | *.tgz | *.z | *.Z | *.taz) gzip -cdfq -- "$1" ;;
    *.bz2 | *.tbz | *.tbz2 | *.bz) bzip2 -cdfq -- "$1" ;;
    *.xz | *.txz | *.lzma | *.tlz) xz -cdfq -- "$1" ;;
    *.zst | *.tzst) zstd -cdfq -- "$1" ;;
    *) $own -- "$1" ;;
    esac
}
die() { printf '%s\n' "$prog: $*" >&2; exit 2; }
readable() {
    [ "$1" = - ] && return 0
    if [ -d "$1" ]; then printf '%s\n' "$prog: $1: Is a directory" >&2; return 1; fi
    [ -e "$1" ] || { printf '%s\n' "$prog: $1: No such file or directory" >&2; return 1; }
    [ -r "$1" ] || { printf '%s\n' "$prog: $1: Permission denied" >&2; return 1; }
}
version() { printf '%s\n' "$prog (cmdbox)"; exit 0; }

do_grep() {
    pat= have= names= quiet= n=0
    opts=()
    case $prog in *egrep) opts+=(-E) ;; *fgrep) opts+=(-F) ;; esac
    files=()
    while [ $# -gt 0 ]; do
        case $1 in
        --) shift; break ;;
        --help) printf '%s\n' "Usage: $prog [OPTION]... [-e] PATTERN [FILE]..." "Look for instances of PATTERN in the input FILEs, using their uncompressed contents if they are compressed." "" "OPTIONs are the same as for 'grep'."; exit 0 ;;
        --version) version ;;
        --regexp=* | --file=*) opts+=("$1"); have=1 ;;
        --regexp | --file) [ $# -gt 1 ] || die "$1: option requires an argument"; opts+=("$1" "$2"); have=1; shift ;;
        --after-context | --before-context | --context | --max-count | --binary-files | --label | --devices | --directories | --include | --exclude | --exclude-dir | --exclude-from | --group-separator) [ $# -gt 1 ] || die "$1: option requires an argument"; opts+=("$1" "$2"); shift ;;
        --with-filename) names=1 ;;
        --no-filename) names=0 ;;
        --quiet | --silent) quiet=1; opts+=("$1") ;;
        --recursive | --dereference-recursive | --directories=recurse | --null-data) die "$1: option not supported" ;;
        --*) opts+=("$1") ;;
        -?*)
            # one letter after the other; the rest of the word may be an argument
            word=${1#-}
            while [ -n "$word" ]; do
                l=${word%"${word#?}"}
                word=${word#?}
                case $l in
                [ef]) if [ -z "$word" ]; then [ $# -gt 1 ] || die "-$l: option requires an argument"; word=$2; shift; fi
                    opts+=("-$l" "$word"); have=1; word= ;;
                [ABCmdD]) if [ -z "$word" ]; then [ $# -gt 1 ] || die "-$l: option requires an argument"; word=$2; shift; fi
                    opts+=("-$l" "$word"); word= ;;
                [rRz]) die "-$l: option not supported" ;;
                H) names=1 ;;
                h) names=0 ;;
                q) quiet=1; opts+=(-q) ;;
                *) opts+=("-$l") ;;
                esac
            done ;;
        *)
            if [ -z "$have" ]; then opts+=(-e "$1"); have=1; else files+=("$1"); fi ;;
        esac
        shift
    done
    if [ -z "$have" ]; then
        [ $# -gt 0 ] || { printf '%s\n' "Usage: $prog [OPTION]... [-e] PATTERN [FILE]..." >&2; case $prog in xz* | lz*) exit 2 ;; esac; exit 1; }
        opts+=(-e "$1"); shift
    fi
    files+=("$@")
    [ ${#files[@]} -gt 0 ] || files=(-)
    [ -n "$names" ] || { [ ${#files[@]} -gt 1 ] && names=1 || names=0; }
    [ "$names" = 1 ] && opts+=(-H) || opts+=(-h)
    rc=1
    for f in "${files[@]}"; do
        readable "$f" || { rc=2; continue; }
        label=$f
        [ "$f" = - ] && label='(standard input)'
        dec "$f" | grep --label="$label" "${opts[@]}"
        st=("${PIPESTATUS[@]}")
        # 141: grep had seen enough
        [ "${st[0]}" -eq 0 ] || [ "${st[0]}" -eq 141 ] || [ "${st[0]}" -eq 2 ] || rc=2
        case ${st[1]} in
        0) [ "$rc" = 2 ] || rc=0; [ -z "$quiet" ] || exit 0 ;;
        1) ;;
        *) rc=2 ;;
        esac
    done
    exit $rc
}

do_cmp() {
    tool=$1; shift
    opts=()
    while [ $# -gt 0 ]; do
        case $1 in
        --) shift; break ;;
        --help) printf '%s\n' "Usage: $prog [OPTION]... FILE1 [FILE2]" "Compare FILE1 to FILE2, using their uncompressed contents if they are compressed." "If FILE2 is omitted, then the files compared are FILE1 and FILE1 stripped of its suffix." "" "OPTIONs are the same as for '$tool'."; exit 0 ;;
        --version) version ;;
        -) break ;;
        -U | -C | -W | -L | -I | -x | -X | -i | -n) opts+=("$1" "$2"); shift ;;
        -*) opts+=("$1") ;;
        *) break ;;
        esac
        shift
    done
    case $# in
    1)
        case $1 in
        *.tgz | *.taz | *.tbz | *.tbz2 | *.txz | *.tlz | *.tzst) b=${1%.*}.tar ;;
        ?*.gz | ?*.bz2 | ?*.xz | ?*.lzma | ?*.zst | ?*.z | ?*.Z | ?*.bz) b=${1%.*} ;;
        *) die "$1: unknown compressed file extension" ;;
        esac
        set -- "$1" "$b" ;;
    2) ;;
    *) die "invalid number of operands; try \`$prog --help' for help" ;;
    esac
    readable "$1" && readable "$2" || exit 2
    exec 4<&0
    if [ "$1" = - ]; then
        dec "$2" | { dec - <&4 | "$tool" "${opts[@]}" - /dev/fd/5; exit ${PIPESTATUS[1]}; } 5<&0
    elif [ "$2" = - ]; then
        dec "$1" | { dec - <&4 | "$tool" "${opts[@]}" /dev/fd/5 -; exit ${PIPESTATUS[1]}; } 5<&0
    else
        dec "$1" | { dec "$2" | "$tool" "${opts[@]}" /dev/fd/5 -; exit ${PIPESTATUS[1]}; } 5<&0
    fi
    st=("${PIPESTATUS[@]}")
    case ${st[0]} in 0 | 141 | 2) exit ${st[1]} ;; esac
    exit 2
}

do_more() {
    case $1 in --help) printf '%s\n' "Usage: $prog [OPTION]... [FILE]..." "Like 'more', but operate on the uncompressed contents of any compressed FILEs."; exit 0 ;; --version) version ;; esac
    opts=()
    while [ $# -gt 0 ]; do case $1 in --) shift; break ;; [-+]?*) opts+=("$1"); shift ;; *) break ;; esac; done
    [ $# -gt 0 ] || { [ ! -t 0 ] || die "Usage: $prog files..."; set -- -; }
    many=$#
    rc=0
    for f; do
        readable "$f" || { rc=1; continue; }
        case $prog$many in z*1) ;; *) false ;; esac || printf '%s\n' "------> $f <------"
        dec "$f" | "${PAGER:-more}" "${opts[@]}"
    done
    exit $rc
}

do_less() {
    case $1 in --help) printf '%s\n' "Usage: $prog [OPTION]... [FILE]..." "Like 'less', but operate on the uncompressed contents of any compressed FILEs."; exit 0 ;; --version) version ;; esac
    LESSOPEN="|- $own -- %s"
    export LESSOPEN
    unset LESSCLOSE
    exec less "$@"
}

do_zipgrep() {
    [ $# -gt 0 ] || { printf '%s\n' "Usage: zipgrep [egrep_options] pattern zipfile [members...]" >&2; exit 1; }
    opts=() names=1 have=
    while [ $# -gt 0 ]; do
        case $1 in
        -h) names= ;;
        -e | -f) opts+=("$1" "$2"); have=1; shift ;;
        -A | -B | -C | -m) opts+=("$1" "$2"); shift ;;
        -?*) opts+=("$1") ;;
        *) break ;;
        esac
        shift
    done
    [ -n "$have" ] || { opts+=(-e "$1"); shift; }
    [ $# -gt 0 ] || { printf '%s\n' "zipgrep: a zip file is needed" >&2; exit 1; }
    zip=$1; shift
    [ -n "$names" ] && opts+=(-H) || opts+=(-h)
    list=$(unzip -Z1 "$zip" "$@") || exit 2
    rc=1
    while IFS= read -r m; do
        case $m in */) continue ;; esac
        # the name is a pattern for unzip
        esc=$(printf '%s' "$m" | sed 's/[][*?\\]/\\&/g')
        unzip -p "$zip" "$esc" </dev/null | grep -E --label="$m" "${opts[@]}" && rc=0
    done <<EOF
$list
EOF
    exit $rc
}

do_force() {
    [ $# -gt 0 ] || { printf '%s\n' "zforce: invalid number of operands; try \`zforce --help' for help" >&2; exit 1; }
    case $1 in --help) printf '%s\n' "Usage: zforce [FILE]..." "Force a .gz extension on all compressed FILEs so that 'gzip' will not compress them twice."; exit 0 ;; --version) version ;; esac
    rc=0
    for f; do
        [ -f "$f" ] || { printf '%s\n' "zforce: $f: not a file" >&2; rc=1; continue; }
        case $f in *.gz | *.tgz | *.z | *-gz | *-z | *_z | *.taz) continue ;; esac
        [ "$(head -c 2 -- "$f" | od -An -tx1 | tr -d ' ')" = 1f8b ] || continue
        if [ -e "$f.gz" ]; then printf '%s\n' "zforce: $f.gz already exists" >&2; rc=1; continue; fi
        mv -- "$f" "$f.gz" && printf '%s\n' "$f -- replaced with $f.gz" || rc=1
    done
    exit $rc
}

do_new() {
    opts=() keep= test= force=
    while [ $# -gt 0 ]; do
        case $1 in
        --help) printf '%s\n' "Usage: znew [OPTION]... [FILE]..." "Recompress files from .Z (compress) format to .gz (gzip) format." "" "  -f  recompress even if a .gz file exists   -t  test the new files" "  -v  verbose   -9  best compression   -K  keep a .Z file that is smaller"; exit 0 ;;
        --version) version ;;
        -f) force=1 ;; -t) test=1 ;; -K) keep=1 ;; -P) ;; -v | -9 | -[1-8]) opts+=("$1") ;;
        --) shift; break ;;
        -*) die "unknown option $1" ;;
        *) break ;;
        esac
        shift
    done
    [ $# -gt 0 ] || { printf '%s\n' "znew: invalid number of operands; try \`znew --help' for help" >&2; exit 1; }
    rc=0
    for f; do
        f=${f%.Z}
        [ -f "$f.Z" ] || { printf '%s\n' "$f.Z not found" >&2; rc=1; continue; }
        if [ -f "$f.gz" ] && [ -z "$force" ]; then printf '%s\n' "$f.gz already exists" >&2; rc=1; continue; fi
        gzip -cd -- "$f.Z" | gzip -c "${opts[@]}" > "$f.gz"
        st=("${PIPESTATUS[@]}")
        if [ "${st[0]}${st[1]}" != 00 ] || { [ -n "$test" ] && ! gzip -t -- "$f.gz"; }; then printf '%s\n' "$f.Z: not changed" >&2; rm -f -- "$f.gz"; rc=1; continue; fi
        if [ -n "$keep" ] && [ "$(wc -c < "$f.Z")" -lt "$(wc -c < "$f.gz")" ]; then printf '%s\n' "$f.Z smaller than $f.gz -- unchanged"; rm -f -- "$f.gz"; continue; fi
        touch -r "$f.Z" -- "$f.gz"
        chmod --reference="$f.Z" -- "$f.gz"
        rm -f -- "$f.Z"
    done
    exit $rc
}

do_exe() {
    back=
    case $1 in
    -d) back=1; shift ;;
    --help) printf '%s\n' "Usage: gzexe [-d] FILE..." "Replace each executable FILE with a compressed version of itself. Make a backup FILE~ of the old version." "" "  -d  decompress each FILE instead"; exit 0 ;;
    --version) version ;;
    esac
    [ $# -gt 0 ] || { printf '%s\n' "gzexe: missing operand; try \`gzexe --help' for help" >&2; exit 1; }
    rc=0
    for f; do
        case $f in -*) f=./$f ;; esac
        if [ ! -f "$f" ] || [ ! -r "$f" ]; then printf '%s\n' "gzexe: $f is not a readable regular file" >&2; rc=1; continue; fi
        first=$(head -c 200 "$f" | tr -d '\0' | sed -n 2p)
        case $first in skip=*) packed=1 ;; *) packed= ;; esac
        if [ -z "$back" ] && [ -n "$packed" ]; then printf '%s\n' "gzexe: $f is already gzexe'd" >&2; rc=1; continue; fi
        if [ -n "$back" ] && [ -z "$packed" ]; then printf '%s\n' "gzexe: $f is not in gzexe format -- file unchanged" >&2; rc=1; continue; fi
        if [ -z "$back" ] && [ ! -x "$f" ]; then printf '%s\n' "gzexe: $f is not executable" >&2; rc=1; continue; fi
        case ${f##*/} in sh | bash | gzip | tail | mktemp | rm | chmod | sleep | cmdbox) if [ -z "$back" ]; then printf '%s\n' "gzexe: $f would depend on itself" >&2; rc=1; continue; fi ;; esac
        tmp=$(mktemp "$f.XXXXXX") || { rc=1; continue; }
        if [ -n "$back" ]; then
            skip=${first#skip=}
            case $skip in '' | *[!0-9]*) skip=0 ;; esac
            tail -n +"$skip" "$f" | gzip -cd > "$tmp"
        else
            cat > "$tmp" <<'EOF'
#!/bin/sh
skip=17
umask 077
d=$(mktemp -d "${TMPDIR:-/tmp}/gztmpXXXXXXXXX") || exit 127
trap 'rm -fr "$d"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
t=$d/${0##*/}
if tail -n +$skip "$0" | gzip -cd > "$t"; then
    chmod 700 "$t"
    "$t" "$@"
    exit
fi
echo "Cannot decompress $0" >&2
exit 127
EOF
            gzip -cv9 "$f" >> "$tmp"
        fi
        if [ $? -ne 0 ]; then rm -f "$tmp"; rc=1; continue; fi
        chmod --reference="$f" "$tmp"
        chown --reference="$f" "$tmp" 2>/dev/null
        ln -f "$f" "$f~" && mv -f "$tmp" "$f" || { rm -f "$tmp"; rc=1; }
    done
    exit $rc
}

case $prog in
zipgrep) do_zipgrep "$@" ;;
*grep) do_grep "$@" ;;
*cmp) do_cmp cmp "$@" ;;
*diff) do_cmp diff "$@" ;;
*less) do_less "$@" ;;
*more) do_more "$@" ;;
zforce) do_force "$@" ;;
znew) do_new "$@" ;;
gzexe) do_exe "$@" ;;
esac