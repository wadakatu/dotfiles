#!/usr/bin/env bash
#
# origin/main の home/scripts と agents を、コミットごとのディレクトリに取り出す。
#   live-sync.sh <dotfiles の checkout> <取り出し先> [<CLAUDE.md の置き先>]
# 取り出したディレクトリのパスを標準出力に 1 行出す。<取り出し先>/current は最新の版への symlink。
#
# 3 つ目の引数があれば、その版の agents/claude/CLAUDE.md を置き先 (~/.claude/CLAUDE.md) へ実ファイルで置く。
# - symlink にしないのは、Cowork セッションが symlink と hard link の ~/.claude/CLAUDE.md を読み飛ばすため
#   (https://code.claude.com/docs/en/memory.md)。
# - 読み取り専用 (0444) で置く。直すのはリポジトリで、マージすれば次の実行で置き換わる。
#   読み取り専用の実ファイルで中身も同じときだけ触らない。手でコピーした書き込み可能なものや symlink は置き換える。
#   書き込める状態で中身が違えば、手でコピーしたか手元で直したものなので、<置き先>.bak.<時刻>.<PID> に残してから置き換える。
#   退避先を実行ごとに分けるのは、同時に動いた別の実行が退避を上書きして手元の編集を失わないため。
# - 置けなくても WARN だけにして成功で返す。呼び出し元は取り出したパスを使うため。
#
# LaunchAgent のスクリプト (home/run-from-main.nix) と、skill・rule・エージェント定義 (home/agent-skills.nix) は
# ここから読む。作業ツリーがどのブランチに居ても、効くのは main にマージした版になる。
#
# - 取り出しは一時ディレクトリで終えてから rename する。途中で失敗しても current は前の版のまま。
# - 取り出した先は読み取り専用にする。その場で直しても次のマージで別の版に切り替わるので、直せないほうが安全。
# - 古い版は消さない。実行中のスクリプトや、後から起動されるパス (agent-resume が Orca のタブに渡す自分のパス) が
#   まだ使っているかを、経過時間では判定できないため。
#   ponytail: 溜まる一方 (1 版あたり数百 KB)。気になったら current が指す版以外を手で消す。
#
# このスクリプト自身は nix store から動く (取り出し先を作る側なので、取り出し先には置けない)。直したら rebuild が要る。
# macOS の BSD のコマンドでも、Home Manager の activation と CI が使う GNU のコマンドでも動くように書く。
set -euo pipefail

repo=$1
live=$2
claude_md=${3:-}
git=${GIT:-git}

# fetch は 15 分に 1 回まで。3 分ごとの LaunchAgent が毎回 GitHub に問い合わせないようにする。
if [ "${LIVE_SYNC_NO_FETCH:-0}" != "1" ] && [ -z "$(find "$repo/.git/FETCH_HEAD" -mmin -15 2>/dev/null)" ]; then
    "$git" -C "$repo" fetch --quiet origin main ||
        echo "WARN: dotfiles の fetch に失敗。手元の origin/main で続ける" >&2
fi

main_sha() { "$git" -C "$repo" rev-parse --verify --quiet 'origin/main^{commit}'; }

mkdir -p "$live"
tmp="$live/.tmp.$$"
link="$live/.current.$$"
cleanup() {
    if [ -e "$tmp" ]; then
        chmod -R u+w "$tmp" 2>/dev/null || true
        rm -rf "$tmp"
    fi
    rm -f "$link"
    [ -z "$claude_md" ] || rm -f "$claude_md.tmp.$$" 2>/dev/null || true
}
trap cleanup EXIT

install_claude_md() {
    local src="$live/$sha/agents/claude/CLAUDE.md"
    [ -f "$src" ] || return 0
    if [ ! -L "$claude_md" ] && [ ! -w "$claude_md" ] && cmp -s "$src" "$claude_md"; then
        return 0
    fi
    if [ -e "$claude_md" ] && [ -w "$claude_md" ] && ! cmp -s "$src" "$claude_md"; then
        local bak
        bak="$claude_md.bak.$(date +%Y%m%d%H%M%S).$$"
        echo "WARN: $claude_md に手元の変更がある。$bak に残して置き換える" >&2
        cp -p "$claude_md" "$bak" || return 1
    fi
    mkdir -p "$(dirname "$claude_md")" &&
        cp "$src" "$claude_md.tmp.$$" &&
        chmod 444 "$claude_md.tmp.$$" &&
        mv -f "$claude_md.tmp.$$" "$claude_md"
}

# 張り替えた後で origin/main を読み直し、進んでいたらやり直す。
# 同時に動く別の実行が fetch して新しい版を公開した後に、古い版を掴んでいたこちらが current を張り替えると、
# 新しい版が古い版に戻る。排他はしない (止まった実行の残したロックで、以後の同期が全部止まるほうが困る)。
for _ in 1 2 3; do
    sha=$(main_sha) || {
        echo "ERROR: $repo に origin/main が無い" >&2
        exit 1
    }

    if [ ! -d "$live/$sha" ]; then
        mkdir "$tmp"
        "$git" -C "$repo" archive "$sha" home/scripts agents | tar -xf - -C "$tmp"
        chmod -R a-w "$tmp"
        # 同じ版を別のプロセスが先に置いていたら、この mv は失敗する (置き先は読み取り専用で、中へは動かせない)。
        # そのときは先に置かれたものを使う。
        mv "$tmp" "$live/$sha" 2>/dev/null || [ -d "$live/$sha" ]
    fi

    if [ "$(readlink "$live/current" 2>/dev/null || true)" != "$sha" ]; then
        ln -s "$sha" "$link"
        # rename(2) で差し替える。ln -sfn は消してから作るので、その間 current が無くなる。
        # 「symlink の指す先へ動かさず、symlink 自体を置き換える」指定は GNU が -T、BSD が -h。
        if mv --version >/dev/null 2>&1; then
            mv -fT "$link" "$live/current"
        else
            mv -fh "$link" "$live/current"
        fi
    fi
    [ -z "$claude_md" ] || install_claude_md || echo "WARN: $claude_md を置けなかった。前の内容のまま" >&2
    cleanup

    [ "$(main_sha || true)" = "$sha" ] && break
done

printf '%s\n' "$live/$sha"
