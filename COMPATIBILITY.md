# 互換性の範囲

互換性の基準は BusyBox ではなく通常の GNU コマンド。
本環境の比較対象は GNU coreutils 9.10、grep 3.12、sed 4.9、diffutils 3.12、
Bash 5.3.9 の sh モード。バージョンによって終了コード等が異なる場合がある。

以下は実装の概要であり、GNU の全オプションの適合宣言ではない。
比較テストは基本的に stdout と終了コードを比較し、stderr の文言は一部だけを検証する。
日本語等の locale データ全体や、すべてのエラー文言の一致は保証しない。

| コマンド | 主な実装範囲 |
|---|---|
| echo / printf | GNU 形式の数値・文字列・浮動小数点の書式、書式再利用、エスケープ、ESC・SGR、`%b`、`\c` |
| base64 | GNU の encode/decode、wrap、ignore-garbage、ファイル・標準入力 |
| md5sum / sha1sum / sha224sum / sha256sum / sha384sum / sha512sum / b2sum | ストリーム計算、text/binary、チェック、quiet/status/strict、BSD tag、escaped filename、NUL 出力 |
| gzip / gunzip / zcat | gzip形式、ストリーム圧縮・展開、CRC/サイズ検証、連結member、`-d -c -k -f -n -N -r -t -S`、圧縮レベル1〜9 |
| whoami / groups / nice / pwdx | ユーザー・グループ表示、niceness指定とexec、PIDのcwd表示 |
| cat | `-n -b -s -E -T -v -A`、複数ファイルをまたぐ行状態 |
| wc | 行・単語・バイト・文字・最大表示幅、合計、files0-from、C/UTF-8 の文字処理 |
| head / tail | 行・バイト、正負・`+N`、サイズ接尾辞、`-q -v -z`。tail の基本的な `-f` |
| grep | BRE/ERE/F、複数パターン・パターンファイル、単語・全行、前後行、再帰、最大件数、`-o -l -L -c -n -b -q -z`、`-P`（独自の Perl 互換エンジン）、カラー |
| sed | GNU sed 4.9 と照合（`tests/sed_compat.py`）。ストリーム処理（`yes \| sed 3q` が終了）、アドレス `N` `$` `/re/IM` `\%re%` `first~step` `addr,+N` `addr,~N` `0,/re/`、全コマンド `{ } = a b c d D e F g G h H i l n N p P q Q r R s t T v w W x y z : #`、s フラグ `g p N i I m M e w`、`\U \L \u \l \E`・`\n \t \xHH \oNNN \dNNN \cX`、`\w \s \b \< \>`、`-n -e -f -E -r -i[SUF] -s -z -u -l --posix --sandbox --expression= --file=` と長いオプションの省略形。`--debug` の整形出力と UTF-8 ロケール固有の挙動は未対応 |
| awk / gawk | gawk 5.3 と照合（`tests/awk_compat.py`・`tests/gawk_compat.py`）。POSIX awk 全体と gawk の拡張: `gensub patsplit asort strtonum typeof` などの関数、`switch`、`@include`・`@load`（主な拡張は内蔵）・名前空間、間接呼び出し、`FPAT`・`FIELDWIDTHS`・`BEGINFILE/ENDFILE`・`RT`、`-M`（多倍長の整数と実数）、`-i inplace`、コプロセス `\|&` と `/inet`、`PROCINFO` による列挙順、`--profile`。`--lint` は受け付けるだけで警告を出さない。デバッガ（`-D`）は無い |
| sort | 数値・一般数値、キー・区切り、逆順・安定・一意・検査、大小文字・空白、出力ファイル、NUL 区切り |
| uniq | 件数・重複のみ・一意のみ・大小文字無視、フィールド・文字スキップ、比較幅、出力ファイル、NUL 区切り。入力は逐次処理し最大行長に比例するメモリを使用 |
| cut | バイト・文字・フィールドの範囲、区切り、補集合、出力区切り、NUL レコード |
| cmp | 通常比較、`-s`、標準入力、省略した第2ファイル、終了コード 0/1/2 |
| diff | GNU diffutils 3.12 互換: 通常/context(-c -C)/unified(-u -U)/ed(-e)/RCS(-n)/side-by-side(-y -W -t --left-column --suppress-common-lines) 形式、ディレクトリ比較(-r -N -P -x -X -S)、-i -b -w -Z -E -B -I --strip-trailing-cr、-p/-F、-L、-s -q、--from-file/--to-file、--color/--palette、-d。比較アルゴリズムは GNU と同じ（共通先頭/末尾の除去、discard_confusing_lines、compareseq とヒューリスティック、shift_boundaries）で、tests/diff_compat.py が本物の GNU diff と数千通り（ランダム入力含む）で出力一致を確認。未対応: -D/--ifdef と --*-format、-l/--paginate、diff3/sdiff |
| cp | GNU cp 9.10 と照合（`tests/cp_compat.py`、64 項目）。`-a -b -d -f -H -i -l -L -n -P -p -r/-R -s -S -t -T -u -v -x -Z`、`--backup[=CONTROL]`、`--preserve[=LIST]`/`--no-preserve`、`--parents`、`--remove-destination`、`--sparse`、`--reflink`、`--attributes-only`、`--update[=WHEN]`、`--strip-trailing-slashes`、ハードリンク保持、再帰時の `-v` 出力、自分自身へのコピー検出 |
| mv / ln | mv: `-b -f -i -n -S -t -T -u -v --backup --update --strip-trailing-slashes`、別デバイスへの移動（コピー後に削除）、上書き・自己移動の検査。ln: `-s -f -i -n -T -t -v -b -S -L -P -r`、`--backup`、ディレクトリへのハードリンク拒否。GNU 形式の診断 |
| mkdir / chmod | mkdir: `-p -m -v -Z`、シンボリック mode、親ディレクトリの u+wx、GNU 形式の診断。chmod: `-R -c -f -v --reference`、octal・symbolic mode、`X`・special bits |
| rm / rmdir | rm: `-f -i -I --interactive[=WHEN] -r -R -d -v --one-file-system --preserve-root --no-preserve-root`、GNU のプロンプト文言（`remove regular empty file`、`descend into directory`、`remove N arguments`）、`.` / `..` の拒否、ルート保護。rmdir: `-p -v --ignore-fail-on-non-empty` |
| ls | GNU ls の書式一式: `-1 -C -x -m -l`（桁揃えは GNU のカラム配置アルゴリズム）、`-a -A -d -R -L -H -F -p --file-type -i -s -k -h --si -n -g -o -G --author -Z`、並び替え `-S -t -X -v -U -r -c -u --sort --time --group-directories-first`、`-I --hide -B`、クォート `-b -N -q -Q --quoting-style`（端末では shell-escape）、`--time-style`（full-iso・long-iso・iso・+FORMAT）、`--full-time`、`-w -T`、`--color`（LS_COLORS）、リンク先の表示と着色 |
| basename / dirname | 複数入力、suffix、NUL 終端、連続 slash と root |
| readlink / realpath | symlink 解決、existing/missing、相対表示、NUL 終端 |
| mktemp | 排他的なファイル・ディレクトリ作成、template・suffix・tmpdir、dry-run |
| env | `-i -u`、変数上書き、PATH 検索と外部コマンド実行 |
| test / [ | 引数数による解釈、否定・括弧・論理式、文字列・整数・ファイル属性、閉じ括弧検証、構文エラーは2 |
| sleep / seq | 単位・小数・複数 sleep、数列の小数・逆順・区切り・書式・equal width |
| sh / ash | 下記参照 |

GNU の仕様に合わせて実装し直したコマンド（`tests/basic_compat.py` で固定の期待値と照合）:

| コマンド | 主な実装範囲 |
|---|---|
| date | `-d`（GNU の日付文字列: 絶対・相対・曜日・`@秒`・タイムゾーン）`-f -r -u -R -I --rfc-3339 -s`、`+FORMAT`（`%-d %_d %^a %10A %N %:z %P` 等のフラグ・幅）、`MMDDhhmm[[CC]YY][.ss]` |
| touch | `-a -m -c -d -f -h -r -t --time`、`-` と時刻ソース競合の検出、GNU と同じ終了コード |
| id / uname / hostname | id の全オプション（`-u -g -G -n -r -z`・ユーザー指定・euid/egid）、uname の `-a -s -n -r -v -m -p -i -o`、hostname の `-s -d -F` |
| chown / chgrp | `-R -H -L -P -h -c -v -f --from --reference --dereference`、`OWNER:GROUP` / `OWNER:` / `:GROUP` / `OWNER.GROUP` |
| env / which / pwd / dirname | env の `-i -u -0 -C -S -v`（終了コード 125/126/127）、which の `-a -s`、pwd の `-L -P` |
| true / false / yes / sync / tee / mkfifo / mknod / clear | `--help`/`--version`、sync の `-d -f`、tee の `-a -i -p --output-error`、mkfifo/mknod の `-m` と引数検証 |
| cksum | `-a crc/bsd/sysv/crc32b/md5/sha1/sha224/sha256/sha384/sha512/blake2b`、`--tag --untagged -c -l -z --raw --base64` |
| kill | `-s -n -SIG -NUM -l -L --`、リアルタイムシグナル、負の pid、util-linux 形式の診断 |
| hexdump | util-linux 形式。`-b -c -C -d -o -x -v -n -s`、`-e`/`-f` の書式言語（反復/バイト数・`%_a %_A %_c %_p %_u`・整数/浮動小数/文字列変換）、重複行の `*` 省略 |
| ps | procps 形式の UNIX 構文（`-e -A -a -x -f -F -l -j -o -p -C -u -U --sort --no-headers`）と BSD 構文（`aux`、`ax`、`u`、`l`、`v` ほか）、列幅・STAT・TIME/START の表記、`-o col=ヘッダ` |
| nice / killall | nice の `-n -N --adjustment` と `-10`/`--10`、終了コード 125/126/127。killall（psmisc）の `-e -I -g -i -l -q -r -s -u -v -w -y -o` と `-SIG` |
| sort / head / tail / uniq | sort: GNU の全順序オプション（`-b -d -f -g -h -i -M -n -R -r -V`）、`-k`/`-t`、`-c -C -m -s -u -z -o`、`--sort=WORD`、`--files0-from`、`--random-source`。head/tail: `-n -c` の `+N`/`-N`/サイズ接尾辞、`-q -v -z`、tail の `-f -F --pid -s --retry`。uniq: `-c -d -D -u -i -f -s -w -z`、`--all-repeated[=M]`、`--group[=M]` |
| tac / rev / nl / fold / paste / comm / expand / unexpand | GNU coreutils 準拠（`nl` の `-b -n -w -s -v -i -l`、`paste -d -s -z` と `-` の共有、`comm -123 --total` など） |
| rg | ripgrep 14.1.1 と照合（`tests/rg_compat.py`、`tests/pcre_compat.py`）。複数プロセスで並列に検索（`-j`、`tests/rg_parallel.py`）。`-P`・`--engine auto` は先読み・後読み・後方参照・再帰・条件・`\K` 等を持つ独自の Perl 互換エンジン。独自の線形時間エンジンによる Rust 形式の正規表現（Unicode クラス・`\p{…}`・`\b{start}` 等・フラグ・名前付きグループ）、`-e -f -F -i -s -S -w -x -v -U --multiline-dotall --crlf --null-data`、`.gitignore`/`.ignore`/`.rgignore`/exclude/グローバル設定、`-g --iglob -t -T --type-add -u -. -L -d --files`、`-n --column -b -o -r -A -B -C -M -m -c -l -q --vimgrep --json --stats --passthru --sort --heading --colors`、`-z --pre -E` |
| expr / timeout / printenv / nproc / tty / arch / truncate / link / unlink / uptime / pidof / pgrep / pkill | expr の全演算子・`match`/`substr`/`index`/`length`・正規表現、timeout の `-s -k --preserve-status --foreground -v` と終了コード 124/125/126/127/137、procps 形式の pgrep/pkill（`-f -x -n -o -u -U -P -g -s -l -a -c -d -v -i`）、pidof（`-s -o -x`） |
| find / xargs | GNU findutils と照合（`tests/findutils_compat.py`）。find: `-H -L -P`、`-name -iname -path -ipath -regex -type -size -mtime -mmin -atime -ctime -newer -perm -user -group -uid -gid -links -inum -empty -readable -writable -executable`、`-maxdepth -mindepth -depth -xdev -prune`、`-print -print0 -printf -ls -delete -quit -exec/-execdir/-ok（; と +）`、`! -a -o , ( )`。xargs: `-0 -d -E -I -i -L -n -s -r -t -a`、引用・エスケープ、終了コード 123/124/125/126/127 |
| stat / du / dd / split / install / od | GNU coreutils 9.10 と照合（`tests/fileutil_compat.py`、133 項目）。od: `-A -j -N -t`（a c d f o u x・サイズ・z）`-v -w -b -c -d -f -h -i -l -o -s -x --endian`、重複行の `*`、複数 `-t` の桁揃え。stat: 既定の長形式・`-c`/`--printf`（幅・フラグ付き書式）・`-t`・`-L`・`-f`（ファイルシステム）。du: `-a -b -B -c -d -D -h --si -k -l -m -L -P -s -S -x --apparent-size --exclude --inodes --time -0 -t`。dd: オペランド全般（`bs ibs obs cbs count skip seek conv iflag oflag status`）と GNU 形式の統計出力。split: `-l -b -C -n -a -d -x -e --additional-suffix --verbose`。install: `-d -D -m -o -g -p -t -T -v -b -S -C` split: `-n`（N・K/N・l/N・l/K/N・r/N・r/K/N）、`--filter`、`-d -x`・開始番号、接尾辞の自動延長、`-t -u -e -a`、入力ファイルの上書き防止（`tests/split_compat.py`。期待値は GNU の文書による。実物の GNU split とは照合していない） |
| df / free | df の `-a -B -h -H -i -k -l -m -P -t -T -x --total`、free の `-b -k -m -g -h --si -l -t -v -w -s -c` |

上記以外にも mount、umount、reboot、poweroff、halt、ping、wget、nslookup、
ifconfig、netstat、route、usleep、help を実装している。
これらは従来の簡易実装を含み、GNU・util-linux・procps・net-tools 等との対応は限定的。
`cmdbox --list` が実際の一覧となる。

## シェル

`sh` / `ash` は字句解析・構文解析・実行を分離した POSIX シェルとして実装し直した
（`src/sh_parse.zig`、`src/sh.zig`）。`tests/sh_compat.py` が 249 本のスクリプトを
`-c` 文字列・スクリプトファイル・標準入力の3方式で `bash --posix` と比較する。

- **構文**: 単純コマンド、パイプライン、`!`、`&&` / `||`、`;` / `&`、`( )` サブシェル、`{ }` グループ、
  `if/elif/else`、`while` / `until`、`for`、`case`（`|` 複数パターン・クォート）、関数定義、
  here-document（`<<` `<<-`・引用付き区切り・複数・パイプ/関数/ループ内）、全リダイレクト
  （`< > >> <> >| n>&m n>&- n<&m`・任意の fd・`exec` による恒久的な付け替え）、行継続、コメント
- **展開**: チルダ、`$name` / `${...}`（`:- - := = :? ? :+ + # ## % %% ${#x}`、拡張として `${x/p/r}` と `${x:off:len}`）、
  `$(...)` / バッククォート、`$((...))`（C の演算子を一通り、`**`、代入演算子、三項、`0x`/8進）、
  `$'...'`、IFS による単語分割、パス名展開（`* ? [...]`）、`"$@"` / `"$*"`、`$? $$ $! $# $- $0 $LINENO $PPID`
- **ビルトイン**: `: . source break continue eval exec exit export readonly return set shift times trap unset
  alias unalias cd read command type hash wait umask getopts local ulimit jobs let`、および `echo printf test [ true false kill pwd`
- **`set` オプション**: `-e -u -f -x -v -n -C -a`、`-o pipefail`、`set -o` の一覧
- **`trap`**: `EXIT` / `ERR` / シグナル名・番号、`trap ''`（無視）、`trap -`（リセット）、一覧、サブシェルでのリセットと独自 EXIT トラップ
- **Bash 拡張**（`tests/bash_compat.py` が 183 本のスクリプトを実物の `bash` と比較）: ブレース展開（列挙・`{1..10..2}`・`{01..05}`・`{a..e}`・入れ子）、
  `[[ ]]`（`== != =~ < > -eq … -nt -ot -ef`・`-v`・`&& || ! ( )`・`BASH_REMATCH`）、`(( ))`・`for (( ; ; ))`・算術の `++ -- N#数字 配列要素`、
  here-string `<<<`・`&>` `&>>`・`|&`・`{fd}>`（変数 fd）、`function` キーワード、`case` の `;&` `;;&`、`select`、`time` / `time -p`、
  プロセス置換 `<(cmd)` `>(cmd)`、`$(<file)`、extglob（`?( ) *( ) +( ) @( ) !( )`、`shopt -s extglob`、`[[ ]]` では常時）、
  配列（添字・連想配列・`+=`・`a=(...)`・`[i]=v`・`${a[@]}` `${a[*]}` `${#a[@]}` `${!a[@]}` `${a[@]:o:n}` `${a[@]/p/r}` `${a[@]:-d}`・負の添字・`unset a[i]`）、
  `+=`・`${x^^} ${x,,} ${x^} ${x,} ${x@Q/U/L/u/l}`・`${!name}` `${!prefix*}`・`${x/#p/r} ${x/%p/r}`・`${@:o:n}`、
  `declare / typeset / local`（`-a -A -i -r -x -l -u -n -p -f -F -g`）、nameref（`declare -n` / `local -n`）、`mapfile / readarray`、
  `read`（`-a -d -n -N -t -u -r -p`）、`printf -v`・`%q`・`%(fmt)T`、`shopt`（一覧・`-s -u -q -p`・`nullglob dotglob extglob lastpipe nocasematch` は動作に反映）、
  `pushd / popd / dirs`、`type -t/-a/-p/-P`、`builtin`、`wait -n`、`trap … RETURN`・`trap -p SIG`、`FUNCNAME`、`PIPESTATUS`、`BASH_REMATCH`、
  `UID EUID BASHPID SECONDS EPOCHSECONDS OSTYPE`
- **`bash` アプレット**: `sh` と同じエンジンに、bash の起動方法・変数・メッセージ・対話機能を加えたもの。`tests/bash_applet.py` が
  `tests/bash_cases.txt` の 279 本を実物の `bash` と比較し（標準出力・終了コード。中から呼ぶ `bash` も cmdbox のもの）、
  `tests/bash_interactive.py` が pty 経由で対話操作 81 項目を確認する（`--real` を付けると同じ期待値を実物の bash で確かめられる）。
  - 起動: `-c -i -l -s -o -O -n -x -e …`、`--login --norc --noprofile --rcfile --posix --noediting --version --help`、
    `/etc/profile`・`~/.bash_profile`・`~/.bash_login`・`~/.profile`・`~/.bashrc`・`BASH_ENV`、`-bash` での起動（ログインシェル）
  - 対話: 行編集（Emacs のキー・貼り付け・全角文字・折り返し）、履歴（`~/.bash_history`・`HIST*`・Ctrl-R・`history`・`fc`・`!!` `!$` `^a^b`）、
    補完（ファイル・コマンド・変数・`complete` / `compgen` / `compopt`）、`PS0`〜`PS4` の `\u \h \w \$ …`、`PROMPT_COMMAND`
  - 言語: `coproc`、`declare -f`・`export -f`、`trap … DEBUG / ERR / RETURN`、`${x@A}` などの `@` 変換、`${ 命令; }`、`globstar`・`failglob`・
    `nocaseglob`・`GLOBIGNORE`、`TIMEFORMAT`、`caller` / `help` / `enable`、`command_not_found_handle`、`exec -a`、`BASH_SOURCE`・`BASH_LINENO`・`BASH_COMMAND`
- 本物の bash が無い環境（この RPM で置き換えた後など）では、`tests/sh_compat.py`・`bash_compat.py`・`bash_applet.py` は本物の 5.3 で記録した
  `tests/bash_expected.json` と比較する。ケースを変えたら、本物の bash を PATH に置いて `tests/bash_reference.py` で記録し直す。
- **`zsh` アプレット**: 同じエンジンに zsh 5.9 の規則を加えたもの。`tests/zsh_compat.py` が `tests/zsh_cases.txt` の結果を、本物の zsh で記録した
  `tests/zsh_expected.json` と比較し（標準出力・終了コード・メッセージ。記録は `tests/zsh_reference.py`）、`tests/zsh_interactive.py` が pty 経由で対話操作 127 項目を確認する（`--real` で本物にも同じ期待値を当てられる）。
  zsh 5.9 付属の関数・Oh My Zsh など 2187 ファイルの構文検査（`-n`）が本物と一致（本物の `-n` が展開まで実行して失敗する 8 個を除く）。
  - 行編集（zle）は Emacs と vi の両方のキー割り当て、テキストオブジェクト、ビジュアルモード、`region_highlight`・`POSTDISPLAY`・`PREDISPLAY`、
    `zle -F` / `-I` / `-M` / `-U`、取り消し、貼り付け（bracketed paste）、`KEYMAP` などの変数を持つ。
  - 補完は zsh 5.9 付属の関数（`compinit`・`_arguments`・`_describe` など）を**変更せずに**動かす。必要な組み込み（`compadd`・`compstate`・`comparguments`・
    `compdescribe`・`computil`・`complist` のメニュー選択・`matcher-list`・`bashcompinit`）を実装した。関数は別パッケージ `cmdbox-zsh-functions` が `/usr/share/zsh/5.9/functions` に置く
    （GPL の 4 個 `_darcs`・`_osc`・`_qdbus`・`_zypper` は含めない。ライセンスは `packaging/zsh/LICENCE`）。
  - 補完以外の小さな関数 58 個は `src/zfunc` に無変更で置き、コメント行を除いて圧縮し本体に入れる（約 20 KB）。`$fpath` に同じ名前のファイルがあればそちらを使う。
    `tests/zsh_functions.py` が、パッケージの物と同じであること・コメントを除いても構文が変わらないこと・主な関数の動作を確認する。`vcs_info`・`promptinit`・`bashcompinit` は大きいので簡易版（`src/sh_zfunc.zig`）。
  - **本物と異なる初期キー**: Page Up / Page Down（`^[[5~` / `^[[6~`）を `history-beginning-search-backward-end` / `-forward-end`（前方一致の履歴検索、カーソルは行末）に、Home / End / Delete（`^[[H` `^[OH` `^[[1~` / `^[[F` `^[OF` `^[[4~` / `^[[3~`）を行頭・行末・1文字削除に割り当て済み。本物ではどれも未割り当て。
  - 端末画面を本物と比べて一致したもの: `git`・`ssh`・`kubectl`・`gh`・`systemctl` など 40 件の補完、zsh-autosuggestions・zsh-syntax-highlighting・
    fast-syntax-highlighting・history-substring-search・Oh My Zsh・pure・powerlevel10k（計 12 件の操作）。
  - モジュール: `zsh/zpty`・`zselect`・`net/tcp`・`net/socket`・`system`・`pcre`・`stat`・`datetime`・`mathfunc`・`parameter`・`zutil` など。
  - `chsh` 等でログインシェルにできる。`/etc/zprofile` が無ければ `/etc/profile` を読む。
- **ジョブ制御**（対話時・端末あり。`tests/jobctl_compat.py` が pty 経由で確認）: `&`（`[1] pid` 表示）、`jobs`（`-l -p -r -s`、bash と同じ桁・`+`/`-` 印）、`fg` / `bg`、`%n %% %+ %- %str %?str`、Ctrl-Z で停止（パイプライン全体）、Ctrl-C、`kill %n`（プロセスグループへ送信）、`wait %n`、`disown`、終了ジョブの通知（`Done` / `Exit N` / `Terminated`）、端末属性の復元 終わったジョブは次のプロンプトの直前にだけ報告して一覧から外すので、同じ行の `cmd & kill %1; wait %1` は負荷が高くても終了状態を返す（bash は報告が先になると `no such job` になる）。報告後も `wait PID` は直近 64 個の終了状態を返す。
- **対話**: PS1/PS2、複数行入力、Ctrl-C（130）、構文エラーからの復帰、Ctrl-D
- PATH に無いアプレット名はこのバイナリ自身で実行する（`cmdbox sh -c 'ls'` でも動く）

## 残る差分・未検証部分

- **全アプレットの全オプションは未実装。** help/version の出力や診断文言も GNU と異なる。
- `zsh` に無いもの: `zsh/curses`・`zsh/zftp`・`zsh/attr`・`zsh/cap`・`zsh/clone` モジュールと、`.so` のモジュールを外から読むこと、`zcompile`（中身のない目印の `.zwc` を書くだけで、読み込みには使わない）。
  `typeset -p` での `-Z`・`-L`・基数付きの変数、`setopt` の一覧の一部、`set -x` の細部、関数定義の前の DEBUG トラップ、貼り付けをやり直した後のカーソル位置、
  複雑な `matcher-list`（`l:…||…=*` の組み合わせ）で補う文字列は、本物と異なることがある。
- `sh` は対話時の行編集・履歴を持たない（`bash` にはある）。
- `bash` は制限付きシェル（`-r`）・`set -o vi` のキー操作・`bind` によるキー変更・`extdebug`・スクリプト内の `set -m`・メール確認・
  メッセージの翻訳を実装していない（`bind` は受け付けて何もしない）。`bash --version` と `BASH_VERSION` は `5.2.37(1)-cmdbox` と名乗る。
  `declare -f` は `$( … )` の内側を書かれたまま出力する（bash は整形し直す）。`help` の説明は1行だけ。
  `PATH` に無いコマンドは、cmdbox が持つものなら内蔵のものを実行する（bash は 127）。
  連想配列の列挙順は挿入順（bash はハッシュ順）。
- 一部の GNU 正規表現拡張、NUL を含む正規表現の処理などに差分がある。
  正規表現は静的リンクした musl の POSIX エンジンを使用する。
- `-P`（rg・grep）は PCRE2 のライブラリではなく独自のバックトラック方式のエンジンで、JIT は無い。探索量に上限があり、
  破滅的なパターンは「match limit exceeded」で終わる。callout は未対応。
- rg は並列でも出力は常にパス順。圧縮ファイル（`-z`）は gzip/bzip2/xz/lzma/zstd を内蔵で、lz4/brotli は外部コマンドで読む。ripgrep とわざと違えた点: `.gitignore` は git と同じ解釈にする
  （`[!a]` は `/` に一致しない、`a//` は何にも一致しない、親ディレクトリのパス付き規則）、
  `-v --stop-on-nonmatch` は常に止まる、最左の一致を取りこぼす不具合は再現しない、`-U -o` は空の一致の行を出す場合がある。
- jq: メモリの解放は入力値ごと（1つの値の処理中は解放しない）。`--stream` は値全体を読んでから流す。
  構文エラーの文言は本家より短い場合がある。
- tar: `--listed-incremental` / `-g` / `-G` の増分バックアップ、マルチボリューム（`-M`）、テープ操作・リモート（`--rsh-command`）、`--exclude-vcs-ignores`、`--owner-map` / `--group-map` は無く、指定するとエラーで止まる。lzip・lzop は外部コマンドで読み書きする（`.Z` は展開のみ内蔵）。xattr・ACL・SELinux の指定は受け付けるだけ。
- patch: git のバイナリ差分は無い（その旨を表示して終了する）。ed 形式は `diff -e` が出す命令（a c d i と `s/.//`）だけを内蔵で処理し、外部の ed は呼ばない。`--merge` は、当てる場所が複数考えられる曖昧な入力では、競合の置き場所や表示する行番号が GNU patch と違うことがある。
- zstd: 辞書は使えるが（`-D`・`--patch-from`）、作れない（`--train` は無い）。`-T`・`--adapt` は受け付けるだけ。圧縮率は本家とほぼ同じ（ソースコード 15 MB で、レベル 13 は約 8 % 小さく、19 は約 1 % 大きい）。圧縮の速度は本家の 1/2〜1/4、展開はほぼ同じ。
- ip: `link addr route rule neigh netns tuntap monitor` のみ（`tunnel xfrm mptcp macsec token …` は無い）。
  テスト環境のカーネルに機能が無いため、`ip rule`、独自テーブル、IPv4 マルチパス、dummy/vlan/macvlan/vxlan/vrf 等の作成は本家との照合ができていない。
- ss: TCP/UDP/RAW/SCTP/DCCP/MPTCP/UNIX/packet/netlink。`--vsock --tipc --xdp`、`-E`、`-D`、SELinux、BPF の詳細は無い。
  テスト環境のカーネルには `unix_diag`・`udp_diag` が無いため、UNIX/UDP は `/proc/net` から読む経路で照合した。`-K` は未検証。
- nc: TLS、プロキシ、`-e` は無い。
- sed の `\`` `\'`（M モードのバッファ境界）、`-z` と M モードの組合せ、Unicode の大文字小文字変換は未対応。NUL を含むパターンスペースへの正規表現は NUL で打ち切られる。word 境界を含む正規表現の `g` 置換は musl 正規表現の制約により低速な経路を使う。
- メモリより大きい入力（`tests/small_memory.py`・`tests/large_file.py`）: sort・diff・strings・xz/lzma の圧縮・tac・shuf・split・xxd -r・rpm2cpio・
  `zstd -l`・`xz -l`・`curl -T/-d/-F`/`file://`・`wget --post-file`・column・端末での less/more・patch の対象ファイルは、入力全体をメモリに置かない。sort は使えるメモリの 1/4（`-S` で変更）を超えると、整列済みの断片を
  `-T`・`$TMPDIR` の名前の無い一時ファイルに書いてマージする。どちらも無ければ `/tmp`・`/var/tmp`・現在のディレクトリのうち、メモリ上（tmpfs）でない最初の場所を使い、全部だめなら `/tmp`（断片は圧縮しない。`--compress-program` は受け付けるだけ）。
  diff は、最初の違いから最後の違いまでの行について 1 行あたり約 50 バイトを使う（行の内容は読み直す）。
  全体を読むもの: jq の 1 つの値、patch の差分そのもの、`patch --merge` と ed 形式の対象ファイル。1 行は必ずメモリに収まる必要がある。
- sort の locale 照合・完全な version sort 等は未達。
- diff の `-D/--ifdef`、`--GTYPE-group-format` / `--line-format` 系、`-l/--paginate` は未実装（`diff3` と `sdiff` コマンドも無し）。
  曖昧な最小差分の選択は GNU と異なる場合がある。極端に異なる大入力では
  trace メモリを制限し、一つの変更区間へフォールバックする。
- cp の ACL・xattr・SELinux・sparse 等は完全には保持しない。特に `-a` は
  mode/owner/time/hardlink を中心とした実装で、GNU archive 全機能の保証ではない。
- ls の複数カラム・全 quoting style・device 番号等、tail の rotation/truncate 対応等に差分がある。
- wget は HTTP/HTTPS、TLS 1.2/1.3、CA/ホスト名/IP SAN/用途/CA制約検証、redirect、chunked、Range再開、認証、HTTPプロキシとHTTPS CONNECT、POST、主要GNUオプションに対応する。
  FTP、再帰取得、cookie jar、HSTS、クライアント証明書、完全なGNU wgetオプションは未実装。
- curl はHTTP/HTTPS/FTP（パッシブ）/file://に対応し、GET/HEAD/POST/PUT/任意メソッド、-L、-f/--fail-with-body、-o/-O、-d/--data-urlencode/--json、-F multipart、-H/-A/-e/-u、cookie jar(-b/-c)、--compressed(gzip/deflate)、-C 再開、-z、-R、進捗表示、HTTPプロキシ/CONNECT、-k/--cacert、-m/--connect-timeout、-w、--retry に対応する。
  HTTP/2（フラグは受理するがHTTP/1.1で通信）、クライアント証明書（`--cert`）、HTTPSプロキシ、NTLM/Negotiate、`--variable`、並列（`-Z`）の同時接続、SFTP/SCP/SMTP等の他プロトコルは未実装。SOCKS4/5・Digest・Unixソケット・`--resolve`・`--limit-rate`・`--next` には対応（`tests/curl_options.py`）。
  nameConstraints/policyConstraints等の未対応証明書制約は拒否する。失効確認（CRL/OCSP）は未対応。
  CA証明書はシステムのPEM bundle、`SSL_CERT_FILE`または`--ca-certificate`で指定する。
- mount の fstab/`-a` 等は未実装。特権操作の実機検証は未実施。
- vi は最小実装（移動・編集・検索・`:`コマンドの一部、busybox vi 風）を提供する。
  visualモード・正規表現検索・マーク・レジスタ複数・`:g`等は未実装。
- awk の `for (k in a)` の列挙順は `PROCINFO["sorted_in"]` を指定しない限り gawk とは異なる。旧パッケージから失われるパスは BUSYBOX-MIGRATION.md を参照。
- 一部の従来アプレットは未対応オプションを無視する。全コマンドが厳密に拒否する段階には未到達。
- musl の allocator で小さい確保をまとめるが、短命アプレット向けに解放を省略する箇所がある。
  シェルの長時間連続実行に対するメモリ上限は未保証。

## 置き換えるパッケージ

RPM は次のパッケージのコマンドを `/usr/bin` に置き、元のパッケージを `Obsoletes` で外す（一覧は `packaging/layout.py` の `REPLACED`、spec の該当行は `packaging/layout.py --spec` が出力する）。

bash・zsh・bzip2・cpio・curl・findutils・gawk・grep・gzip・jq・netcat・patch・ripgrep・sed・tar・telnet・time・tree・unrar・unzip・which・xxd・xz・zip・zstd

`zgrep`・`zdiff`・`zless`・`xzgrep`・`bzmore`・`zipgrep` なども含む。Fedora 44 の実物で記録した結果と `tests/replace_compat.py` で照合する。

- **無くなるコマンド:** `gawkbug`・`unzipsfx`・`zipcloak`・`zipnote`・`zipsplit`。
- **無くなる付属物:** `libjq.so`、gawk の `/usr/share/awk` と拡張ライブラリ、各コマンドの man ページと `/etc/profile.d` の設定（`grep`・`which` の別名）。
- **機能の差:** 上の「残る差分」を参照。特に tar の増分バックアップ、curl のクライアント証明書、gawk のデバッガ、zstd の辞書作成（`--train`）は無い。必要なら元のパッケージを残す。
- **対象外:** coreutils・util-linux・procps-ng・iproute・diffutils・less・binutils などは、cmdbox に無いコマンドが多いため置き換えない。wget1/wget2 も、再帰取得などが無いため外さない。
- **ライブラリ:** libcurl・xz-libs・bzip2-libs・libzstd は別パッケージなので影響しない。

## カラー・エスケープの検証

`tests/color_compat.py` は `echo`・`printf`・sh の ESC 出力をバイト単位で比較する。
ls/grep/diff の ANSI SGR、配色指定、reset、無色出力、PTY の自動判定も確認する。
16色・256色・RGB のシーケンスの描画そのものは利用端末の機能に依存する。

ランダムなスクリプトによる sed の差分ファジングは `tests/sed_fuzz.py cmdbox /path/to/gnu-sed`、有名なワンライナー集は `tests/oneliners_compat.py cmdbox gawk /path/to/gnu-sed`。sed は `tests/sed_compat.py cmdbox /path/to/gnu-sed`、awk は `tests/awk_compat.py cmdbox gawk` でGNU版と差分比較する（基準が GNU 版でない場合は結果が無意味）。

通常比較は `tests/gnu_compat.py`、ファイル操作は `tests/fs_compat.py`。
これらの通過件数はテストケースの件数であり、全仕様への適合率ではない。

## BusyBox RPMからの移行

`packaging/busybox-paths.list`に旧RPMの146コマンドパスを固定して収録する。
`packaging/layout.py`が実装済みアプレットとの共通部分だけを標準パスに配置し、
未実装一覧を`BUSYBOX-MIGRATION.md`へ出力する。146パスすべてに対応するアプレットがある（全オプションの実装を意味しない）。
これらを標準配置して既存コマンドを置き換える。
GNU等も同じパスを所有する場合、RPM更新には`--replacefiles`が必要となる。
全アプレットはprivateリンクでも公開し、`/bin/busybox <command>`のdispatchにも対応する。

gzip圧縮のビット列はGNU gzipと同一とは限らないが、GNU版との相互展開を検証する。
旧compress形式（`.Z`）とpack形式は展開できる。
追加ユーティリティの診断文言・help/version等もGNU全仕様を網羅していない。

`tests/wget_compat.py` は外部通信なしでHTTP/HTTPSと不正証明書の拒否を検証する。
ホストのwgetがBusyBox版の場合も実行できる。GNU版との追加比較は`GNU_WGET=/path/to/gnu-wget`で指定する。
テスト用公開鍵・秘密鍵は`tests/tls/`に同梱する。実運用には使用しない。
TLSはZig 0.16のMITライセンス実装に証明書ポリシーとTLS 1.2 ECDSA対応を追加したものを使用する。

`tests/uniq_cut_compat.py`はuniqの逐次処理、長い行、NULレコード、書き込み失敗、
cutの範囲指定とオプションの検証を行う。64 MiBの入力を32 MiBのメモリ制限で処理する。
`GNU_COREUTILS_DIR=/path/to/gnu/bin`を指定するとGNU版との追加比較も行う。
比較先は`--version`でGNU coreutilsであることを確認し、cmdbox自身との自己比較を防ぐ。

## System utilities (sysutil.zig, fuser.zig)

| Command | Status |
|---------|--------|
| renice | util-linux compatible (-n, -p/-g/-u, legacy PRIORITY form, messages) |
| time | GNU time (-p -v -f -o -a, default format) |
| dmesg | /dev/kmsg: -r -t -T -l -c -C -n; output identical to util-linux |
| logger | /dev/log datagram; -t -p -i -s -f -u; identical wire format |
| sysctl | /proc/sys: -a -n -N -e -w -p -q; identical to procps output |
| lsmod / insmod / rmmod | /proc/modules, finit_module, delete_module |
| swapon / swapoff / mkswap | byte-identical swap header to util-linux mkswap |
| chroot / pivot_root / reset / killall5 / dnsdomainname / add-shell / remove-shell | implemented |
| fuser | psmisc-compatible output (-a -k -m -s -u -v -w -SIGNAL -l) |
| less / more | pager.zig: cat when stdout is not a tty (more prints file headers); interactive paging with search, -N -S -R -F -X -i -s, +N, +/pat |
| lsattr / chattr | attr.zig: flag letters and 22-column layout from libe2p; -R -a -d -l -v / +-= modes, -f -v |\n| losetup | losetup.zig: -a -l -j -f --show -d -D -c -r -o --sizelimit -P -n -O --raw; verified against util-linux on a real loop device |\n| pstree | pstree.zig: psmisc-identical tree drawing (ASCII/UTF-8), -a -p -g -c -n -s -u -T -t -h -H -l -A -U; merging, 127-column argument truncation and escaping match psmisc 23.7 |
| top | top.zig: procps-ng layout in batch mode (-b -n -d -p -u -U -o -w -c -H -i -S -E -1; summary lines, column widths, sort order and truncation compared with procps 4.0.6) and a basic interactive display (q P M T N R c 1 i H). Known gaps: -1 lists every CPU (procps lists every second one on a wide machine), no field/colour editing, no k/r/renice keys |
| xz / unxz / xzcat / lzma / unlzma / lzcat | xz.zig + lzmacodec.zig: own LZMA/LZMA2 encoder and decoder; .xz (crc32/crc64/sha256/none, concatenated streams, -l) and .lzma; cross-checked in both directions with xz 5.8.2. -4 to -9 and all -e levels use binary trees and optimal parsing (lzmaopt.zig) and get the same size as xz (within 1 %); -0 to -3 use hash chains and are at most about 1 % larger. `-T`: like xz, blocks of 3 × dictionary size in parallel (processes, default one per processor, fewer if memory is short), `-T1` = one block; .lzma is never parallel, nor is decompression |
| bzip2 / bunzip2 / bzcat | bzip2.zig: own BWT compressor and decoder (multi-block, concatenated streams, -1..-9, -d -z -t -c -k -f -q -v); messages and exit codes compared with bzip2 1.0.8; output sizes within a few bytes of the reference. Not supported: randomised blocks, -vv block details |
| cpio | cpio.zig: -o -i -p -t, newc/crc/odc/bin (archives are byte-identical to GNU cpio 2.15; extraction, listing, hard links, -d -m -u -v -V -0 -L -R -D -F -I -O -f -n -B -C -l --quiet --no-absolute-filenames compared with the reference). Not supported: tar/ustar formats, -A append, -r rename, multi-volume |
| rpm2cpio | rpm2cpio.zig: skips lead/signature/header and writes the payload; gzip, xz, bzip2, lzma and zstd payloads (zstd via zstdcodec.zig), uncompressed payloads |
| unzip | zip.zig: ZIP and ZIP64, stored + deflate, self-extractor prefixes. `-l -v -t -p -c -q -o -n -j -D -d DIR -x`, `-Z1`, patterns. File names are decoded as UTF-8 flag (bit 11) → Info-ZIP Unicode Path field → `-O/-I/--charset` (default `auto`: UTF-8, then CP932/Shift_JIS, EUC-JP, CP437), so archives from Japanese Windows extract with correct names (tables in `charset_tables.zig`, generated by `tools/gen_charset.py`). Rejects `..`/absolute paths, symlinks with unsafe targets, never writes through symlinks. Verified against Info-ZIP unzip on real archives (`tests/archive_compat.py`). Encrypted entries: ZipCrypto and WinZip AES-128/256 (`-P PASSWORD`, or asked on the terminal; wrong passwords exit with 82). Split archives `NAME.z01 … NAME.zip` are read transparently. Not supported: bzip2/LZMA/deflate64 members, AES-192, zipinfo output other than `-Z1` |
| zip | zip.zig: create/update/delete (`-r -j -q -y -D -u -f -d -m -x -i -@ -0..-9`), deflate with store fallback, UT timestamps, Unix modes and symlinks (`-y`), ZIP64 for >4 GiB files / >65535 entries. `--charset NAME` (`-UN=NAME`) stores names as UTF-8 (default, bit 11 set) or CP932/CP437/Latin-1 (plus a Unicode Path field). `-P PASSWORD` / `-e` encrypt with ZipCrypto, `--aes256` / `--aes128` with WinZip AES (AE-2). Output accepted by Info-ZIP unzip, 7-Zip and Python zipfile. Not supported: `-FS`, writing split archives, comments |
| unrar | unrar.zig + rarcore.zig + rar3.zig + ppmd.zig: RAR 5.x/7.x (LZ, delta/E8/E8E9/ARM filters, solid, dictionaries up to 4 GiB) and RAR 2.9-4.x (LZ, PPMd var.H, standard VM filters E8/E8E9/Itanium/Delta/RGB/Audio, solid). `x e l lb v t p`, `-o+ -o- -y -ep -inul`, `-O/--charset` for OEM file names of RAR 4 archives (Unicode names are used when stored). Every extracted file is CRC-checked; 58 real RAR 4/5 archives were decoded and compared with libarchive. Encryption: RAR 5 (AES-256, PBKDF2-HMAC-SHA256, password check value, keyed checksums) and RAR 3/4 (AES-128), including encrypted headers (`-p<pw>`/`-hp<pw>`, or asked on the terminal; wrong password exits 11). Multi-volume sets (`.part1.rar …`, `.rar .r00 …`) are joined, also when started from a later volume. Not supported: RAR 1.x/2.0 compression, custom (non-standard) RARVM programs, recovery records |
| modinfo | modinfo.zig: ELF .modinfo reader for .ko, .ko.xz/.gz/.bz2/.zst; lookup by name (modules.dep) or alias (modules.alias); -a -d -l -p -n -0 -m -F -k -b; output identical to kmod 34.2 for all 1041 modules of this system. Module signature fields (sig_id, signer, ...) are not printed |
| switch_root | switch_root.zig: util-linux algorithm (move mount, chroot, delete the initramfs contents, exec init, -c console). Refuses to do anything unless it runs as PID 1 on a ramfs/tmpfs root; the destructive path could not be exercised on this system, only the argument and guard paths were tested; error message wording is from memory of util-linux |
| mount / umount | mount.zig: listing (mountinfo + utab, -t/-l), fstab lookup and -a, LABEL/UUID/PARTUUID sources, loop devices (-o loop, regular files), fs detection and trial, mount.<type> helpers (also with --fake), bind/rbind/move/remount/propagation, new mount API (fsopen/fspick/mount_setattr) with kernel error messages. Output, resulting mountinfo and error text were compared with util-linux 2.41.5 inside private mount namespaces (tmpfs, ext4/btrfs loop images). Not done: utab updating, user (non-root) mounts, --mkdir, --map-users/--map-groups, -N namespace, colors |
| ifconfig / route / netstat | nettools.zig: net-tools 2.10 layout. ifconfig: listing (-a -s), flags/mtu/addresses/ether/counters/IPv6/aliases, configuration (up/down, address, netmask, broadcast, mtu, metric, txqueuelen, hw ether, promisc/allmulti/arp, IPv6 add/del). route: table (-n -e), add/del via SIOCADDRT/SIOCDELRT. netstat: -t -u -w -x -a -l -n -p -e -o -W -r -i -4 -6; data checked against ss and ip on this system. Not done: netstat -s/-g/-M, name resolution through DNS (only /etc/hosts, /etc/networks, /etc/services), route -C/-F, IPv6 routes, -c continuous mode |
| ping / nslookup | nettools2.zig: ping in iputils layout (unprivileged ICMP sockets with raw fallback; -c -i -W -w -s -t -q -n -D, statistics and rtt line, unreachable errors via the error queue); nslookup in BIND layout with its own UDP/TCP DNS client (A AAAA NS CNAME SOA PTR MX TXT SRV ANY, reverse lookups, server argument, -type -port -timeout). Not done: IPv6 ping, interactive nslookup, flood/adaptive ping, record route |
| halt / poweroff / reboot | power.zig: systemd style options (--halt -p --reboot -f -w -d -n --no-wall --help). Without -f the request goes to systemctl when systemd runs, otherwise a signal to PID 1 (SIGUSR1/SIGUSR2/SIGTERM); -f syncs and calls reboot(2). The old version rebooted at once without any option. Only the systemctl hand-off and option handling were exercised (through a fake systemctl); the real reboot paths were never run |
| chvt / fgconsole | sysutil2.zig: VT_ACTIVATE/VT_WAITACTIVE/VT_GETSTATE/VT_OPENQRY; usage text, exit codes (64 usage) and messages compared with kbd 2.9.0 (`-V` prints the kbd version string) |
| fstrim | sysutil2.zig: FITRIM on mount points, `-a -A -I -o -l -m -t -v -n --quiet-unsupported`, suffixes (KiB/MB...), reverse mountinfo order with device de-duplication like libmount; messages and exit codes compared with util-linux 2.41.5 (the discard path itself could not be exercised: no TRIM-capable filesystem here) |
| eject | sysutil2.zig: device/mount point resolution, unmount, CDROMEJECT/CLOSETRAY/LOCKDOOR/SELECT_SPEED/SELECT_DISC, `-t -T -n -d -m -v -a -i -x -c`; error messages compared with util-linux. Not done: SCSI (`-s`) / tape (`-q`) eject sequences, `-X` speed list |
| blkid | blk.zig: `-p -O -s -o full/value/device/export/udev/json -t -l -L -U -d -D`; vfat, ext2/3/4, xfs, btrfs, ntfs, exfat, f2fs, erofs, squashfs, iso9660 (Joliet), swap, LUKS, LVM2, apfs, GPT and DOS tables (also logical partitions). Output and exit codes compared with util-linux 2.41.5 (`tests/blk_compat.py`; xfs, f2fs, erofs, LUKS, LVM2 and apfs only where the tools to make them exist). There is no cache: `-c` and `-g` are accepted and do nothing. Other file systems, `-i`, `-n`, `-u`, `-S` and `-k` are not supported |
| lsblk | blk.zig: `-a -A -b -d -e -f -i -I -J -l -n -o -p -P -r -T -y -H`, 39 columns (`lsblk -H`). What is on a device is read from the device itself, and from `/run/udev/data` only if it may not be opened; util-linux asks udev first and shows nothing if udev missed a change. Not supported: `-D -E -m -M -N -O -Q -s -S -t -v -w -x -z`, `--sysroot` |
| findmnt | blk.zig: `-s -A -f -i -M -R -S -T -t -O -a -b -D -J -l -n -o -P -r -v -y -H --real --pseudo --tree`, 19 columns. Text is never cut to the width of the terminal. Not supported: `-p` (poll), `-x` (verify), `-F`, `-N`, `-C`, `-d`, `-e`, `-k` other than the default |
| amixer | alsa.zig: `scontrols scontents sget sset`, `-c -D -M -R -q`; values `N`, `N%`, `NdB`, with `+`/`-`, one per channel with commas, `mute unmute toggle cap nocap playback capture`. Needs no alsa-lib: of its configuration only `defaults.ctl.card` is read. Written from the kernel interface and read on a real USB card, read and set on a virtual HDA card; the output has not been compared with alsa-utils. Not supported: `controls contents cget cset events`, enumerated controls |
| alsactl | alsa.zig: `store restore init`, `-f -F -I -g`; the state file has the format of alsa-utils, and cards that are not plugged in keep their part. `init` has one method for all cards (the main control at -20 dB, the others at 0 dB) and returns 0. Not supported: `daemon monitor kill nrestore rdaemon` |
| findfs | sysutil2.zig: `LABEL= UUID= PARTLABEL= PARTUUID=` through /dev/disk/by-*, fallback probing of /proc/partitions (ext2/3/4, xfs, btrfs, vfat, swap, iso9660 labels and UUIDs); output/exit codes identical to util-linux 2.41.5 |
| fsck | sysutil2.zig: dispatcher for fsck.<type> (fstab / -t / superblock detection, -A -R -N -T -V -t, passthrough options, `--`), helper search path and `-N` output compared with util-linux 2.41.5. Checks run one after another (-P/-s accepted, no parallelism), no progress bars (-C), no -M/-l |
| lspci | pci.zig: sysfs + pci.ids; default, `-n -nn -D -s -d -m -mm -vmm -x -xxx -xxxx -k -t -tv -tn -tnn -tD -v` compared with pciutils for every device on this machine (64 comparisons incl. other tools in tests/sysutil2_compat.py). `-vv` prints the `-v` output (no register decoding), `-k` module lists come from modules.alias (the reference cannot load libkmod here, so they are not compared), no -b/-P/-M/-A/-O/-H/-F, config space beyond 256 bytes only for root |
| lsusb | pci.zig: default listing from sysfs with usb.ids, `-s -d -t -V`; no reference tool on this machine, so the layout follows usbutils from memory (3-digit bus/port numbers in `-t`; unknown vendor/product fall back to the sysfs strings). `-v` descriptor dumps and `-D` are not implemented |
| passwd / chpasswd | passwd.zig: shadow-utils behaviour on /etc/shadow (or /etc/passwd when it holds the hash), `-R root`; passwd `-d -e -l -u -S -a -i -n -w -x -q`, interactive change with no-echo prompts and mismatch handling; chpasswd `-e -m -c NONE/DES/MD5/SHA256/SHA512 -s rounds`, all-or-nothing update. Hashes (SHA-512 default, 16-char salt) verified with perl crypt() in tests/passwd_compat.py (27 checks). No reference tool on this machine, messages follow shadow 4.x from memory; no yescrypt, no PAM/quality checks, no -k/-r |
| su | su.zig: util-linux options (`- -l -c -s -m -p`, arguments for the shell), /etc/shadow without PAM. For others than root it needs a copy that is setuid (`install -m 4755 cmdbox /usr/bin/su`); every other applet gives the privilege up at once. Users without a password are refused. With /etc/su-first-password present and root still `!unprovisioned`, the first su at a terminal chooses root's password. tests/su_compat.py (root, 27 checks) |
| arping | nettools3.zig: iputils 20250605 layout; output, exit codes, -c -w -i -I -s -f -q -b -D -U -A -V and error messages compared with the real tool on the LAN (route lookup picks lo for local destinations). Integer-only -i like iputils |
| rdate / whois / telnet / traceroute / ftpput | nettools3.zig, verified against fake servers and loopback (tests/nettools3_compat.py, 19 checks; no reference binaries). rdate: RFC868 TCP/UDP, -s -p (prints when neither given); whois: -h -p, IANA referral following; telnet: option negotiation (ECHO/SGA/TTYPE/NAWS), raw tty mode, ^] prompt, 2 s grace after stdin EOF; traceroute: UDP and `-I` ICMP probes, -n -m -q -w -f -p -s, !H/!N/!X flags, layout of traceroute 2.x; ftpput: passive STOR, -u -p -P -v. Not done: whois server maps, telnet commands beyond quit/close, traceroute -T/-6/-g |
| crond | crond.zig: busybox-style daemon on /var/spool/cron/crontabs (`-c DIR -f -b -L FILE -d`), per-user files run as the owner through `sh -c`, `VAR=value` lines, `@reboot/@hourly/@daily/@weekly/@monthly/@yearly`, lists/ranges/steps/month and weekday names, cron's day-of-month OR day-of-week rule; hidden `-Z EPOCH` runs the jobs due in that minute once (used by tests/crond_compat.py, 20 checks). Not done: /etc/crontab, MAILTO, syslog logging, DST handling |
| udhcpc / udhcpd / dumpleases / dhcprelay | dhcp.zig: busybox 1.22 layout. udhcpc: DISCOVER/OFFER/REQUEST/ACK over AF_PACKET, script actions deconfig/bound/renew/nak/leasefail with the usual env (interface ip subnet mask broadcast router dns domain hostname lease serverid siaddr ntpsrv mtu opt53), unicast renew at T1 and broadcast rebind at T2, `-i -s -n -q -R -t -T -A -r -F/-H -V -p -B`; udhcpd: config file (start end interface max_leases lease_file pidfile opt_lease offer_time decline_time min_lease auto_time siaddr sname boot_file static_lease option …), busybox lease-file format, DISCOVER/REQUEST/RELEASE/DECLINE; dumpleases `-a -r -f`. Verified end-to-end between two network namespaces (tests/dhcp_compat.py, 13 checks). dhcprelay is a minimal relay and was not exercised. Not done: `-x` options, `-a` ARP check, udhcpd option 82/BOOTP file serving, client background mode, IPv6 |
| fdisk | fdisk.zig: `-l [disk...]`, `-V`, `--help`; DOS (primary + extended/logical chains) and GPT tables with the util-linux column layout, disk header (model, sector and I/O sizes from the BLK ioctls), type-name tables, "not in disk order" and physical-boundary notes; output identical to util-linux 2.41.5 for every disk of this machine and for sfdisk-generated images (tests/fdisk_compat.py). Interactive editing (create/delete/write) is not implemented and is refused with an error |
| mkfs.vfat / mkfs.fat / mkfs.msdos / mkdosfs | mkfs.zig: FAT12/16/32 (automatic width and cluster size, `-F -n -i -s -S -r -R -f -M -D -h -C -v`, BLOCKS argument), FAT32 FSINFO and backup boot sector, boot message code, volume-label entry. Images pass the real `fsck.fat -n` for sizes 1 MiB–2 GiB and all options, and are loop-mounted, written to and re-checked. The layout is **not** byte-identical to dosfstools (reserved-sector alignment, fake CHS geometry and total-sector trimming differ). Not done: bad-block lists (`-c -l`), `-m`, `--mbr`, Atari variant, `-g`, 12-bit FAT floppy presets |
| mke2fs / mkfs.ext2 / mkfs.ext4 | mkfs.zig: ext2 revision 1 with `filetype` + `sparse_super`, and ext4 (`-t ext4`, or as `mkfs.ext4`) with `has_journal ext_attr dir_index filetype extent 64bit flex_bg sparse_super large_file huge_file dir_nlink extra_isize metadata_csum`; same block size, inode ratio and journal size defaults as e2fsprogs 1.47. `-b -i -N -m -I -L -U -q -n`, for ext4 also `-O` (most of the features above can be left out with `^`; unknown ones are refused), `-J size=MiB`, `-E lazy_itable_init=0` and `-E offset=BYTES`; `-d DIRECTORY` fills either kind from a directory as e2fsprogs does (owners, modes, times, hard and symbolic links, devices, holes, extended attributes and ACLs; an existing `lost+found` is merged; large directories are not indexed, `e2fsck -D` does that), and too little space or too few inodes are refused before anything is written; blocks-count in blocks after `-b`, else KiB, or with a suffix `s k m g t`. Unused inode tables are left to the kernel to clear, as mke2fs does. Images from 1 MiB to 5 TB pass `e2fsck -fn`; debugfs and resize2fs work on them; the kernel mounts, fills and recovers them after a kill. Not done: ext3 (refused; `-j` is ignored), `-d` with an archive, `resize_inode`, `orphan_file`, `metadata_csum_seed`, bigalloc, quota, discarding the device first. mkfs.ext4 is an applet only; the RPM does not replace the e2fsprogs command |
| ntpd | nettools3.zig: SNTP client (v4 packets, origin-timestamp check, offset/delay), `-p peer[:port] -n -q -w -d -S script`; steps the clock above 128 ms (first sync always) and slews smaller offsets with adjtimex, daemon polls every 64 s; `-w` only prints the offset. Verified against a fake NTP server (the clock itself was never set during tests). Not done: server mode (`-l`), drift file, multi-peer selection beyond the lowest delay |
| hdparm | hdparm.zig: `-a[N] -r[0|1] -g -f -z -t -T -i/-I` and the default report (multcount, IO_support, readonly, readahead, geometry) through BLK*/HDIO ioctls; values match `blockdev` and sysfs. `-i/-I` print Model/FwRev/SerialNo only. ATA features (-S -y -Y -W -A -B -M -C -H, full identify decoding) are rejected as unsupported |
| dpkg | dpkg.zig: status database queries `-l -s -L -S --print-architecture --version`, `--compare-versions` (full Debian ordering, tested with 25 vectors), `-i/--unpack` (ar + control/data tar via gz/xz/bz2 helpers, symlinks/hardlinks/dirs, maintainer scripts, status + info/*.list), `-r`, `-P`, `--admindir --instdir --root`. Verified on generated .deb files in a scratch root (tests/dpkg_compat.py, 44 checks). No dependency resolution/conflict checking, no conffile handling, no triggers, `--configure`/`--audit` are no-ops |
| mkfs.reiser | refuses with an error: ReiserFS creation is not implemented (the file system is deprecated and removed from Linux 6.13) |

## Deliberate GNU-bug parity (with an opt-out)

- **`grep -o -w`, shorter-match retry.** When the longest match fails the `-w` word test, GNU grep
  retries shorter matches at the same start, but from the second `-o` match on it computes the retry
  window relative to the search offset (a bug in `dfasearch.c`), so some valid shorter matches are
  dropped. cmdbox reproduces GNU's output by default. Set `CMDBOX_GREP_CORRECT=1` to get the
  intended behaviour (e.g. `echo 'x-b,bb' | grep -E -ow 'c?.{1,2}'` prints `x`, `b`, `bb` instead of
  GNU's `x`, `bb`).
- **Binary files** (no `-a`): NUL bytes act as line terminators when matching, as in GNU grep, so
  `-c`/`-n` counts agree. With `-a`, patterns outside the DFA subset (back-references, `\w`, `\<`, ...)
  are still evaluated by musl's `regexec`, which stops at an embedded NUL.

## New tools (jq, tar, patch, zstd, ip, ss and small ones)

Each is compared with the installed original by the script named; without the original the scripts check fixed expectations.

| Command | Status |
|---------|--------|
| jq | jq.zig + jqlang.zig + jqvalue.zig: the language of jq 1.8.1 (paths and updates, `reduce foreach label limit`, destructuring with `?//`, functions with closures, modules, `getpath … ltrimstr splits ascii @format strings`, regular expressions, dates, `$__loc__`, `input`, `limit`) and the options `-n -r -j -a -s -c -C -M -S -e -f -L --tab --indent --unbuffered --stream --stream-errors --seq --arg --argjson --slurpfile --rawfile --args --jsonargs --raw-output0`. `tests/jq_compat.py`: 1,023 recorded answers plus random programs |
| tar | tar.zig: `-c -x -t -r -u -d -A --delete`; ustar, GNU, pax (read and write), sparse files, long names, links, devices; gzip, bzip2, xz, lzma and zstd built in; `-C -T -X --exclude --strip-components --transform -p --numeric-owner --owner --group --mode --mtime --sort -O -k -W -v --totals -V --test-label -K --backup --suffix --to-command` … `tests/tar_compat.py` |
| patch | patch.zig: unified, context, normal and git diffs, fuzz, offsets, `-R -N -p -F -l -f -t -E -o -r -b -V -z -B -Y -T -Z --dry-run --posix`, rename/copy/mode of git, rejects, `--merge[=diff3]`, `--ifdef`, ed scripts; messages of GNU patch 2.8. `tests/patch_compat.py` |
| zstd / unzstd / zstdcat | zstd.zig + zstdcodec.zig: own encoder (levels 1-19, `--fast`, `--long`, checksum, dictionaries with `-D` and `--patch-from`) and decoder (windows up to 2 GiB with `--long=31`, skippable and concatenated frames), `-d -t -l -c -o -f -k -r --rm -q -v`; checked in both directions with zstd 1.5.7. `tests/zstd_compat.py` |
| ip | ip.zig + iplink.zig + iproute.zig + ipnetns.zig: `link addr route rule neigh netns tuntap monitor` with `-4 -6 -s -d -j -p -br -o -c -t -ts -n -N -a -b -force`; same text and JSON as iproute2 6.17. `tests/ip_compat.py` runs in network namespaces of its own |
| ss | ss.zig: `-a -l -n -r -o -e -m -p -T -i -s -t -u -w -x -0 -d -S -M -4 -6 -f -A -K -H -Q -O -N -F --tos --cgroup --inet-sockopt`, `state`/`exclude` and filter expressions; same columns as iproute2 6.17 for every terminal width. `tests/ss_compat.py` |
| tree | tree.zig: `-X -c -x --du --inodes --device --timefmt --gitignore --gitfile --filesfirst --metafirst --matchdirs -a -d -l -f -L -P -I --prune --filelimit -p -u -g -s -h -D -F -Q -t -v -U -r --sort --dirsfirst -i -C -J -o`. `tests/tools_compat.py`, also for the following |
| watch | watch.zig: `-n -d[=permanent] -t -b -e -g -q -c -p -w -x`, colours, resizing |
| column | column.zig: util-linux: fill mode, `-t` tables with `-N -H -R -O -T -E -l -d -s -o -L`, `-J` |
| shuf | shuf.zig: `-e -i -n -o -r -z --random-source` (same order as GNU for the same source) |
| strings / xxd | bintext.zig: `strings -a -n -t -o -e -f -s -w`; `xxd -a -b -c -d -e -g -i -l -n -o -p -r -s -u` |
| nc | nc.zig: TCP, UDP and Unix sockets, `-l -k -p -s -z -w -q -N -d -n -v -4 -6 -U` |
| flock / setsid | proclock.zig: util-linux: `flock -s -x -u -n -w -o -E -c -F --verbose` on files and descriptors; `setsid -c -f -w` |
