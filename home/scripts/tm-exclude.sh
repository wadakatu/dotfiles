#!/usr/bin/env bash
#
# AI ツール (Claude Code / Claude デスクトップ / Codex / Orca / herdr) のログ・キャッシュ・worktree と、
# 作り直せる開発キャッシュを Time Machine から外し続ける。開発コードの本体 checkout と設定・memory は残す。
# launchd から 15 分ごとに実行される。定義は home/launch-agents.nix。
#
# 除外は sticky (tmutil addexclusion、項目自体に xattr が付く) で付ける。sudo も Full Disk Access も要らないが、
# 項目が消えて作り直されると外れ、新しい worktree や版の上がった DB ファイルにも付かない。
# 毎回パターンで探し直して、印の無いものにだけ付ける。親に付いた印は子にも効く (tmutil isexcluded で確認)。
# 固定パス除外 (addexclusion -p) は root が要り、パターンで拾う対象を覆えないので使わない。
#
# 手で確認するとき:
#   bash ~/www/personal/dotfiles/home/scripts/tm-exclude.sh && tmutil isexcluded ~/.codex/sessions
#
set -uo pipefail

# launchd の PATH は最小なので後ろに足す (tests/tm-exclude.sh が偽の tmutil を前に差し込めるように)。
PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin"
export PATH

X=com.apple.metadata:com_apple_backup_excludeItem

# worktree を探すディレクトリ (空白区切り) は公開リポに置かず、手元の設定ファイルで渡す。環境変数で渡した値が勝つ。
# 空なら worktree の走査は飛ばす (Orca と Codex の worktree は下の固定リストの親で外れる)。
CONFIG="${TM_EXCLUDE_CONFIG:-$HOME/.config/tm-exclude.env}"
_env="$(declare -p ROOTS 2>/dev/null || true)"
# shellcheck source=/dev/null
[ -f "$CONFIG" ] && . "$CONFIG"
eval "$_env"
ROOTS="${ROOTS:-}"
[ -n "$ROOTS" ] || echo "$(date '+%F %T') ROOTS is empty: worktrees are not searched (set it in $CONFIG)"

H="$HOME"
AS="$H/Library/Application Support"
fixed=(
    # Claude Code (settings・rules・skills・agent-memory・projects/*/memory は残す)
    "$H/.claude/cache" "$H/.claude/debug" "$H/.claude/file-history" "$H/.claude/paste-cache"
    "$H/.claude/session-env" "$H/.claude/sessions" "$H/.claude/shell-snapshots" "$H/.claude/tasks"
    "$H/.claude/telemetry" "$H/.claude/downloads" "$H/.claude/plugins/cache" "$H/.claude/plugins/marketplaces"
    "$H/.claude/history.jsonl" "$H/.claude/stats-cache.json" "$H/.claude/gh-pr-status-cache.json"
    # Claude デスクトップ
    "$AS/Claude/vm_bundles" "$AS/Claude/Cache" "$AS/Claude/Code Cache" "$AS/Claude/claude-code" "$AS/Claude/claude-code-vm"
    # Codex (config・auth・memories_*・state_*・goals_*・queue_* は残す)
    "$H/.codex/sessions" "$H/.codex/archived_sessions" "$H/.codex/worktrees" "$H/.codex/cache"
    "$H/.codex/tmp" "$H/.codex/.tmp" "$H/.codex/shell_snapshots" "$H/.codex/plugins"
    "$H/.codex/history.jsonl" "$H/.codex/session_index.jsonl"
    # Orca・herdr の worktree 置き場
    "$H/orca/workspaces" "$H/.herdr/worktrees"
    # 作り直せる開発キャッシュ
    "$H/.cache" "$H/.npm/_cacache" "$H/.bun/install/cache" "$H/go/pkg/mod"
    "$H/.local/share/claude/versions"
    "$H/.local/share/mise/installs" "$H/.local/share/mise/downloads"
)

candidates() { # 印の無い対象を NUL 区切りで出す
    find "${fixed[@]}" -maxdepth 0 ! -xattrname "$X" -print0 2>/dev/null
    # 版付きの名前は版が上がると別ファイルになる
    [ -d "$H/.codex" ] && find "$H/.codex" -mindepth 1 -maxdepth 1 \
        \( -name 'logs_*.sqlite*' -o -name 'thread_history_*.sqlite*' \) ! -xattrname "$X" -print0
    # 会話ログは <UUID>.jsonl と <UUID>/。同じ階層の memory/ などは名前が合わないので残る
    [ -d "$H/.claude/projects" ] && find "$H/.claude/projects" -mindepth 2 -maxdepth 2 \
        -name '????????-????-????-????-????????????*' ! -xattrname "$X" -print0
    local r
    for r in $ROOTS; do
        [ -d "$r" ] || continue
        # Claude Code の worktree 置き場 (<repo>/.claude/worktrees)
        find "$r" \( -name node_modules -o -name vendor -o -name .git \) -prune -o \
            -maxdepth 4 -type d -path '*/.claude/worktrees' ! -xattrname "$X" -print0
        # 手で作った linked worktree。.git がファイルで gitdir が <repo>/.git/worktrees/ を指すもの。
        # 本体 checkout (.git がディレクトリ) と submodule (gitdir が .git/modules/ を指す) は残る
        find "$r" \( -name node_modules -o -name vendor -o -name .git \) -prune -o \
            -mindepth 1 -maxdepth 4 -type d ! -xattrname "$X" -exec grep -qs '^gitdir: .*/worktrees/' {}/.git \; -print0
    done
}

# ponytail: 作られてから次の実行まで (最長 15 分) は外れていない。その間のバックアップには入る
list=$(mktemp)
trap 'rm -f "$list"' EXIT
candidates >"$list"
n=$(tr -cd '\0' <"$list" | wc -c | tr -d ' ')
# BSD xargs は入力が空なら実行しない
xargs -0 tmutil addexclusion <"$list" || { echo "$(date '+%F %T') tmutil addexclusion failed ($n items)"; exit 1; }
[ "$n" -gt 0 ] && echo "$(date '+%F %T') excluded $n items"
exit 0
