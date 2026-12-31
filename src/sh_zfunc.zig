// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_zfunc.zig - functions that zshrc files autoload, for when there is no zsh directory in $fpath
const std = @import("std");

pub const functions = std.StaticStringMap([]const u8).initComptime(.{
    .{ "colors", 
    \\typeset -Ag color colour fg bg fg_bold bg_bold fg_no_bold bg_no_bold
    \\local n i=0
    \\color=(00 none 01 bold 02 faint 03 italic 04 underline 05 blink 07 reverse 22 normal none 00 bold 01 underline 04 reverse 07)
    \\for n in black red green yellow blue magenta cyan white default; do
    \\  [[ $n = default ]] && i=9
    \\  color[$n]=3$i; color[bg-$n]=4$i; color[3$i]=$n; color[4$i]=bg-$n
    \\  fg[$n]=$'\e['"3${i}m"; bg[$n]=$'\e['"4${i}m"
    \\  fg_bold[$n]=$'\e['"01;3${i}m"; bg_bold[$n]=$'\e['"01;4${i}m"
    \\  fg_no_bold[$n]=$'\e['"00;3${i}m"; bg_no_bold[$n]=$'\e['"00;4${i}m"
    \\  (( i++ ))
    \\done
    \\typeset -g reset_color=$'\e[00m' bold_color=$'\e[01m'
    },
    .{ "bashcompinit", 
    \\complete() { return 0 }
    \\compgen() { return 1 }
    },
    .{ "promptinit", 
    \\prompt() {
    \\  case $1 in
    \\    -l) print 'Currently available prompt themes:'; print 'off default redhat' ;;
    \\    off) PS1='%# ' ;;
    \\    redhat) PS1='[%n@%m %1~]%(#.#.$) ' ;;
    \\    -*|'') ;;
    \\    *) PS1='%B%F{green}%n@%m%f%b %B%F{blue}%~%f%b %# ' ;;
    \\  esac
    \\}
    },
    .{ "vcs_info", 
    \\emulate -L zsh
    \\setopt extendedglob
    \\typeset -g vcs_info_msg_0_= vcs_info_msg_1_=
    \\local dir=$PWD head branch action fmt repo git staged unstaged ctx
    \\while [[ ! -e $dir/.git ]]; do
    \\  [[ $dir = / || -z $dir ]] && return 0
    \\  dir=${dir:h}
    \\done
    \\git=$dir/.git
    \\[[ -f $git ]] && { git=${"$(<$git)"#gitdir: }; [[ $git = /* ]] || git=$dir/$git }
    \\[[ -r $git/HEAD ]] || return 0
    \\head="$(<$git/HEAD)"
    \\if [[ $head = ref:* ]]; then branch=${head#ref: refs/heads/}; else branch=${head[1,7]}...; fi
    \\[[ -d $git/rebase-merge || -d $git/rebase-apply ]] && action=rebase
    \\[[ -f $git/MERGE_HEAD ]] && action=merge
    \\[[ -f $git/CHERRY_PICK_HEAD ]] && action=cherry
    \\[[ -f $git/BISECT_LOG ]] && action=bisect
    \\ctx=:vcs_info:git:${1:-default}:${dir:t}
    \\if zstyle -t $ctx check-for-changes; then
    \\  command git diff --no-ext-diff --quiet 2>/dev/null || { zstyle -s $ctx unstagedstr unstaged || unstaged=U }
    \\  command git diff --no-ext-diff --cached --quiet 2>/dev/null || { zstyle -s $ctx stagedstr staged || staged=S }
    \\fi
    \\if [[ -n $action ]]; then
    \\  zstyle -s $ctx actionformats fmt || fmt=' (%s)-[%b|%a]%u%c-'
    \\else
    \\  zstyle -s $ctx formats fmt || fmt=' (%s)-[%b]%u%c-'
    \\fi
    \\zformat -f vcs_info_msg_0_ "$fmt" s:git b:$branch a:$action u:$unstaged c:$staged r:${dir:t} R:$dir S:${${PWD#$dir}#/} i: m:
    },
    .{ "up-line-or-beginning-search", 
    \\typeset -g __searching __savecursor
    \\if [[ $LBUFFER == *$'\n'* ]]; then zle .up-line-or-history; __searching=
    \\else
    \\  [[ $LASTWIDGET = $__searching ]] && CURSOR=$__savecursor
    \\  __savecursor=$CURSOR __searching=$WIDGET
    \\  zle .history-beginning-search-backward
    \\  zle .end-of-line
    \\fi
     },
    .{ "down-line-or-beginning-search", 
    \\typeset -g __searching __savecursor
    \\if [[ $LBUFFER == *$'\n'* ]]; then zle .down-line-or-history; __searching=
    \\else
    \\  [[ $LASTWIDGET = $__searching ]] && CURSOR=$__savecursor
    \\  __savecursor=$CURSOR __searching=$WIDGET
    \\  zle .history-beginning-search-forward
    \\  zle .end-of-line
    \\fi
     },
    .{ "edit-command-line", 
    \\local f=$(mktemp)
    \\print -rn -- "$BUFFER" > $f
    \\${=VISUAL:-${EDITOR:-vi}} $f < /dev/tty > /dev/tty
    \\BUFFER="$(<$f)"
    \\CURSOR=$#BUFFER
    \\rm -f $f
    },
    .{ "url-quote-magic", "zle .self-insert" },
    .{ "bracketed-paste-magic", "zle .bracketed-paste" },
    .{ "select-word-style", ":" },
    .{ "run-help", "man ${1:-zsh}" },
    .{ "zmv", 
    \\emulate -L zsh
    \\setopt extendedglob
    \\local f n=0 w=0 v=0 cmd=mv from to o
    \\while getopts :nvwWfiCLM o; do
    \\  case $o in
    \\    n) n=1 ;; v) v=1 ;; w) w=1 ;; W) w=2 ;; C) cmd='cp' ;; L) cmd='ln' ;;
    \\  esac
    \\done
    \\shift $((OPTIND - 1))
    \\from=$1 to=$2
    \\integer k=0
    \\(( w == 2 )) && while [[ $to = *[*?]* ]]; do to=${to/[*?]/"\${$((++k))}"}; done
    \\(( w )) && from=${from//(#m)[*?]/($MATCH)}
    \\[[ $0 = zcp ]] && cmd=cp
    \\for f in ${~from}; do
    \\  [[ $f = (#b)${~from} ]] || continue
    \\  set -- "$match[@]"
    \\  local new=${(e)to}
    \\  (( n || v )) && print -r -- $cmd -- ${(q-)f} ${(q-)new}
    \\  (( n )) || command ${=cmd} -- $f $new
    \\done
    },
});
