# 🧰 cmdbox — 1つのバイナリに、使い慣れたLinuxコマンドを。

[**English**](README.md) · [**日本語**](README-ja.md)

![Linux](https://img.shields.io/badge/platform-Linux-2E3440?logo=linux&logoColor=white)
![Zig](https://img.shields.io/badge/written_in-Zig_0.16.x-F7A41D?logo=zig&logoColor=white)
![Static](https://img.shields.io/badge/build-static_musl-2563EB)
[![MPL 2.0](https://img.shields.io/badge/license-MPL--2.0-brightgreen)](LICENSE)

![cmdbox バナー](assets/cmdbox-banner.svg)

**cmdboxは、Linux向けのコンパクトなZig製マルチコールコマンド集です。** 普段使う複数のコマンドを1つの実行ファイルにまとめました。GNU coreutils、grep、sed、diffutils、一般的な`sh`の動作を参考にしながら、小さなバイナリと扱いやすい配布形態を目指しています。

> **互換性について：** 現時点ではGNUコマンドやシェルの**完全な置き換えには対応していません**。すべてのコマンド・オプションを実装しているわけではありません。対応範囲と既知の差分は[COMPATIBILITY.md](COMPATIBILITY.md)をご覧ください。

## ✨ cmdboxの特徴

| | 特徴 |
|---|---|
| 📦 **実行ファイルは1つ** | 複数のコマンドを`cmdbox`から呼び出せます。 |
| 🪶 **小さなサイズ** | `ReleaseSmall`、strip、musl静的リンクを活用。 |
| 🔌 **実行時の共有ライブラリ不要** | 単一のLinux ELFとして配布できます。 |
| 🛠️ **クロスターゲットビルド** | Zigでx86、x86-64、ARM Linux向けにビルド可能。 |
| 🎨 **端末に優しい表示** | `ls`・`grep`・`diff`のカラー表示やANSIエスケープに対応。 |
| 🧪 **互換性を検証** | GNUコマンドなどと出力・動作を自動比較。 |
| 📦 **RPMを作成可能** | 通常のLinux環境や専用rootfs向けにパッケージ化。 |

## 🚀 まず使ってみる

Linuxに**Zig 0.16.x**をインストールして実行します。

```sh
# Linuxホスト向け（musl静的リンク構成）
zig build

# 実装済みコマンドの一覧
./zig-out/bin/cmdbox --list

# コマンドを実行
./zig-out/bin/cmdbox ls -la
```

Zigによる通常のビルドでは、別途クロスコンパイラを準備したり外部ソースをダウンロードしたりする必要はありません。生成されるファイルは**`zig-out/bin/cmdbox`**です。

## 🖥️ 使用例

### いつものコマンドをまとめて実行

```sh
cmdbox --list
cmdbox ls -la
cmdbox grep --color=always -n 'pattern' file
cmdbox diff --color=always -u old new
```

これらの例では`cmdbox`が`PATH`に登録されていることを想定しています。ビルド直後の状態では`./zig-out/bin/cmdbox`に読み替えてください。

### 🎨 カラー表示

```sh
cmdbox ls --color=auto
cmdbox grep --color=always -n 'pattern' file
cmdbox diff --color=always -u old new

LS_COLORS='di=01;34:ln=01;36:ex=01;32:*.zig=33' cmdbox ls --color=always
GREP_COLORS='ms=01;31:fn=35:ln=32:se=36' cmdbox grep --color=always -Hn pattern file
```

`ls`・`grep`・`diff`は`--color=auto`、`always`、`never`に対応しています。**初期設定は無色**です。`auto`では標準出力が端末につながっているかを判定するので、パイプやファイルへの出力には色を付けません。`grep`は`TERM=dumb`なども考慮します。設定には`ls`の`LS_COLORS`、`grep`の`GREP_COLORS`、`diff`の`--palette`を使用できます。

### 🌈 ANSIエスケープとシェルのクォート

```sh
cmdbox echo -e '\e[31mRed\e[0m'
cmdbox printf '\033[1;34m%s\033[0m\n' 'Bold blue'
cmdbox printf '%b\n' '\e[38;5;196m256 colors\e[0m'
cmdbox printf '\e[38;2;12;34;56mRGB\e[0m\n'
cmdbox sh -c "echo \$'\e[32mGreen\e[0m'"
```

- **`echo -e`**：`\a`、`\b`、`\e`、`\f`、`\n`、`\r`、`\t`、`\v`、`\\`、8進数・16進数、出力を打ち切る`\c`に対応。`-E`で展開を無効化できます。
- **`printf`**：書式文字列と`%b`のエスケープ展開に対応。`\uHHHH`と`\UHHHHHHHH`も使用できます。
- **`sh`**：ANSI C形式の`$'…'`クォートを扱えます。

ANSI SGRシーケンスで通常色・256色・RGB（True Color）を出力できます。実際の色の表示は端末側の対応に依存します。`printf`からカーソル移動や画面消去のシーケンスも出力できます。

### 🐚 bash: スクリプトにも対話にも使えるシェル

```sh
cmdbox bash                              # 行編集・履歴・補完・~/.bashrc
cmdbox bash script.sh arg                # bash スクリプトの実行
cmdbox bash -c 'echo "${BASH_VERSINFO[@]:0:2}"'
ln -s "$(command -v cmdbox)" ~/bin/bash  # "#!/usr/bin/env bash" で始まるスクリプト用
```

`bash`アプレットは`sh`と同じエンジンに、bashの機能を加えたものです。起動ファイルとオプション、配列と`[[ ]]`、coproc、`trap … DEBUG`、プログラム可能な補完、`\u@\h:\w\$`形式のプロンプト、`history`と`!!`が使えます。動作は本物のbashと比較して確認しています。未対応の機能（制限付きシェル、viのキー操作、`bind`など）は[COMPATIBILITY.md](COMPATIBILITY.md)にあります。RPMでは`/bin/bash`もcmdboxになります。

### 🐚 zsh: 同じエンジンで動くzsh

```sh
cmdbox zsh                               # ~/.zshrc・プロンプト・ウィジェット・右プロンプト・履歴
cmdbox zsh -c 'a=(b c); echo ${(U)a[1]} **/*.zig(.om[1])'
usermod -s /bin/zsh "$USER"              # RPMを入れた後、ログインシェルにする
```

zsh 5.9の展開フラグ、グロブ修飾子、`zstyle`、`zparseopts`、`autoload`、フック、オプション、`emulate`が使え、動作は本物のzshと比較しています。行編集はEmacsとviのキーに対応し、補完はzsh 5.9付属の関数（`compinit`）をそのまま動かします（別パッケージ`cmdbox-zsh-functions`。入れなくても動きます）。小さくて便利な関数（`history-search-end`・`edit-command-line`・`select-word-style`・`surround`・`cdr`・`zmv`・`zargs`・`zcalc`など58個）は本体に入っているので、`autoload`だけで使えます。Page Up / Page Downは、入力済みの文字で始まる履歴をさかのぼる・戻るキーです。Home / End / Deleteもそのまま使えます（`bindkey`で変更できます）。履歴はRPMの`/etc/zshrc`の設定で`~/.zsh_history`に残り、次に開いたシェルでも使えます。Oh My Zsh、powerlevel10k、pure、zsh-autosuggestions、zsh-syntax-highlightingも、本物と同じ画面になることを確認しています。

RPMは`bash`と`zsh`のパッケージを置き換え、`/bin/sh`・`/bin/bash`・`/bin/zsh`はcmdboxになります。新しいアカウントのシェルはzshです。既存のアカウントは、変更するまで今のシェルのままです。

同じように、`bzip2`・`cpio`・`curl`・`findutils`・`gawk`・`grep`・`gzip`・`jq`・`netcat`・`patch`・`ripgrep`・`sed`・`tar`・`telnet`・`time`・`tree`・`unrar`・`unzip`・`which`・`xxd`・`xz`・`zip`・`zstd`のパッケージも置き換えます。失われるコマンドと機能の差は[COMPATIBILITY.md](COMPATIBILITY.md)の「置き換えるパッケージ」にまとめています。

### 🔎 rg: ディレクトリをまとめて検索

```sh
cmdbox rg 'TODO|FIXME'                   # 再帰検索。.gitignore・隠しファイル・バイナリは除外
cmdbox rg -t py -w -C2 parse src/        # 種類・単語単位・前後2行
cmdbox rg -g '!*.min.js' -l -S needle    # glob で除外、ファイル名だけ、スマートケース
cmdbox rg -o '(\w+)@example' -r '$1'     # 置換して表示（ファイルは変更しません）
cmdbox rg -U 'struct \{\n.*id' --json    # 複数行、JSON 出力
```

[ripgrep](https://github.com/BurntSushi/ripgrep) 14 と同じオプションと正規表現構文を使えます。Unicode 対応の正規表現エンジンは独自実装で、実行時間は入力長に比例し、破滅的なバックトラックは起きません。`-P`を付けると、先読み・後読みや後方参照を使えるPerl互換エンジンに切り替わります。検索は複数のCPUに分担させ（`-j N`）、結果は常にパス順に並びます。詳細は[COMPATIBILITY.md](COMPATIBILITY.md)をご覧ください。

### 🧩 jq・tar・patch・zstd・ip・ss など

```sh
cmdbox curl -s https://example.com/data.json | cmdbox jq -r '.items[] | [.id, .name] | @tsv'
cmdbox tar -czf src.tar.gz --exclude=.git src/   # gzip・bzip2・xz・lzma・zstd を内蔵
cmdbox zstd -9 big.log                           # big.log.zst を作成。展開は zstd -d、zstdcat
cmdbox patch -p1 --dry-run < fix.diff
cmdbox ip -br addr; cmdbox ip route get 1.1.1.1
cmdbox ss -tlnp                                  # どのプロセスがどのポートで待ち受けているか
cmdbox tree -L 2 -h; cmdbox watch -d -n1 'ls -l'
cmdbox sha512sum -c SHA512SUMS                   # sha224sum・sha384sum・b2sum も
```

`xxd`、`strings`、`shuf`、`column`、`nc`、`flock`、`setsid`もあります。`tar`・`patch`・`jq`・`zstd`・`ip`・`ss`は独自実装で、本家の出力と比較しながら作りました。未対応の機能は[COMPATIBILITY.md](COMPATIBILITY.md)にまとめています。

### 🗜️ アーカイブ: zip / unzip / unrar（Windows のファイル名に対応）

```sh
cmdbox unzip archive.zip                 # 日本語Windows(CP932/Shift_JIS)のファイル名を自動判定
cmdbox unzip -O sjis -d out archive.zip  # 文字コードを指定: auto, utf-8, cp932/sjis, euc-jp, cp437, latin1
cmdbox zip -r backup.zip dir             # 既定はUTF-8名。古いWindowsツール向けは --charset cp932
cmdbox unrar x archive.rar dest/         # RAR 5.x/7.x と RAR 2.9〜4.x（LZ・PPMd・フィルタ）。l/lb/t/p/e も使用可
```

ZIPのファイル名はUTF-8フラグ → Info-ZIP Unicode Path 拡張 → `-O` 指定 → 自動判定（UTF-8、CP932、EUC-JP、CP437）の順で解釈し、ディスクには常にUTF-8で書き出します。`..` や絶対パスは拒否します。パスワード付きアーカイブは `unzip -P PW`、`unrar x -pPW`（ZipCrypto・WinZip AES・RAR 3/4/5、ヘッダ暗号化も可。パスワード省略時は端末で入力）で展開でき、`zip -P PW [--aes256]` で作成できます。分割ZIP（`.z01`/`.zip`）と複数ボリュームRAR（`.part1.rar`、`.rar/.r00`）は全ボリュームを連結して読み込みます。RAR 1.x/2.0は未対応です。

## 🔧 ターゲット別のビルド

| ターゲット | コマンド |
|---|---|
| Linuxホスト向け・musl静的リンク | `zig build` |
| 32bit x86 / i686 | `zig build -Dtarget=x86-linux-musl -Dcpu=pentiumpro` |
| 32bit ARM hard-float / Cortex-A7 | `zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7` |
| x86-64デバッグ用 | `zig build -Dtarget=x86_64-linux-musl -Doptimize=Debug -Dstrip=false` |

**HTTPS/TLSを含むリリースビルドの実測サイズ**（Zig 0.16.0、`ReleaseSmall`、strip。有効なバージョンや設定によって変動します）：

| ターゲット | バイト数 | 約 |
|---|---:|---:|
| x86_64-linux-musl | 2,869,216 | 2,802 KiB |
| x86-linux-musl / i686 | 3,020,908 | 2,951 KiB |
| arm-linux-musleabihf / Cortex-A7 | 2,981,336 | 2,912 KiB |

生成物は`file zig-out/bin/cmdbox`、`readelf -l zig-out/bin/cmdbox`、`readelf -d zig-out/bin/cmdbox`で確認できます。ELFのビット数、インタープリター、共有ライブラリ依存を調べられます。x86-64 Linuxで32bit x86版を実行するには、カーネルのIA32実行対応が必要です。また、`SystemCallArchitectures=native`を設定したsystemdユニット（udevルールのヘルパーなど）の中では、32bit版は`SIGSYS`で強制終了されます（カーネルログには`fatal signal 31`と記録されます）。ホストと同じアーキテクチャのパッケージを導入してください。ARM版は実機でも動作を確認してください。

## 📦 RPM作成とBusyBoxからの移行

```sh
make rpm                         # 既定はホストと同じアーキテクチャのstatic RPMとSRPM
make rpm RPM_ARCH=i686            # アーキテクチャ指定
make srpm                        # SRPMのみ
make source                      # ソースアーカイブのみ
make rpm RPM_TOPDIR=/absolute/path
```

ソースは`.tar.bz2`、RPMとSRPMのペイロードもbzip2で圧縮します。
生成先は`rpmbuild/SOURCES/`、`rpmbuild/SRPMS/`、`rpmbuild/RPMS/<arch>/`です。
Zig 0.16.x、rpmbuild、Python 3、binutils、bzip2、gzipと比較用GNUコマンドを使用します。
`./package.sh --target x86_64`のようにアーキテクチャを明示しても作成できます。

本体は`/usr/bin/cmdbox`に配置し、`/bin/busybox`からも呼び出せます。
`Provides: busybox`と`Obsoletes: busybox < 2.0`により旧パッケージを置き換えます。
Zig実装のHTTP/HTTPSにより`Provides: wget`も提供します。外部のダウンロードコマンドには依存しません。
**IPv6:** `ping`・`traceroute`・`nslookup`・`telnet`・`whois`・`rdate`・`ntpd`・`ftpput`・`wget`・`curl`はIPv4とIPv6の両方で動きます（`ping`・`traceroute`・`telnet`・`wget`・`curl`は`-4`／`-6`で指定可能。`ping6`・`traceroute6`もあります）。リンクローカルアドレスは`ping fe80::1%eth0`または`ping -I eth0 fe80::1`のように指定します。`route -6`でIPv6経路の表示・追加・削除ができます。`arping`とDHCP系はIPv4専用です。
HTTPSの検証にはシステムのPEM CA bundleまたは`--ca-certificate`を使用します。
146コマンドは旧BusyBoxの所有パスに配置し、既存コマンドを置き換えます。
旧BusyBoxに加えてGNU等も同じパスを所有している環境では、RPMのファイル置換指定が必要です。
事前検査は`rpm -Uvh --test --replacefiles rpmbuild/RPMS/x86_64/cmdbox-0.4.0-b1.x86_64.rpm`で行えます。
`make rpm`はパッケージ作成だけを行い、インストールはしません。

| 配置 | リンク先 |
|---|---|
| `/bin/<applet>` | `busybox` |
| `/sbin/<applet>` | `../bin/busybox` |
| `/usr/bin/<applet>`・`/usr/sbin/<applet>` | `../../bin/busybox` |

全アプレットは`/usr/libexec/cmdbox/`からも使えます。
旧BusyBoxが所有していなかったコマンドも、このディレクトリと`cmdbox <command>`で呼び出せます。
`/usr`の統合・分離の両方でリンクを検証し、本体へのsetuidは設定しません。

旧パッケージの146コマンドすべてに対応するコマンドがあります。ただし、全オプションを実装しているわけではありません（`vi`は最小実装です）。
アップグレード前に[COMPATIBILITY.md](COMPATIBILITY.md)の残る差分を確認してください。
オプションはBusyBox独自仕様ではなく、GNU・util-linux・procps等を基準にします。

## 🧪 サイズだけでなく、動作も検証

```sh
python3 tests/compat.py zig-out/bin/cmdbox
python3 tests/gnu_compat.py zig-out/bin/cmdbox
python3 tests/fs_compat.py zig-out/bin/cmdbox
python3 tests/color_compat.py zig-out/bin/cmdbox
python3 tests/temp_compat.py zig-out/bin/cmdbox
python3 tests/extended_compat.py zig-out/bin/cmdbox
python3 tests/compression_compat.py zig-out/bin/cmdbox
python3 tests/wget_compat.py zig-out/bin/cmdbox
sudo python3 tests/ipv6_compat.py zig-out/bin/cmdbox
python3 tests/package_layout.py
```

出力・終了コード、ファイル内容・権限・リンク・属性、ANSIバイト列、PTYを使った自動色判定などを比較します。RPMの`%check`でもx86系では比較テストを実行します。全ターゲットで共有ライブラリ依存を検証しますが、ARM版の実行は別途実機で確認します。`mount`や`reboot`などの**特権操作は比較テストで実行しません**。

最新の対応コマンド、オプション、残る差分については**[COMPATIBILITY.md](COMPATIBILITY.md)**と`cmdbox --list`を参照してください。

## 🤝 開発への参加

互換性の違いや問題の報告を歓迎します。再現に使用した`cmdbox`コマンド、期待したGNUコマンドの動作、実際の出力・終了コード、ターゲットのアーキテクチャ、Zigのバージョンを添えていただけると、修正と検証がしやすくなります。

## 📜 ライセンス

ソースコードは**[Mozilla Public License 2.0（MPL-2.0）](LICENSE)**です。静的リンクするmuslの通知は[`LICENSE.musl`](LICENSE.musl)に含まれています。

---

**cmdbox** — 使い慣れたLinuxコマンドを、コンパクトな静的バイナリで。互換性も実測で確かめる。🧰
