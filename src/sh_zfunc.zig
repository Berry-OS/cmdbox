// Copyright © 2026 Yuichiro Nakada / Project Berry Linux
// SPDX-License-Identifier: MPL-2.0

// sh_zfunc.zig - functions that zshrc files autoload, for when there is no zsh directory in $fpath
const std = @import("std");

/// Those of zsh 5.9 are in src/zfunc, unchanged; these stand in for larger ones.
pub fn get(name: []const u8) ?[]const u8 {
    return reduced.get(name) orelse @import("texts.zig").function(name);
}

const reduced = std.StaticStringMap([]const u8).initComptime(.{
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
});
