#!/usr/bin/env bash
# home/scripts/tm-exclude.sh が外すもの・残すものと、2 回目は何も渡さないことを確かめる。CI (macOS) と手元で回す。
#   bash tests/tm-exclude.sh
# tmutil は偽物 (渡された項目を記録し、本物と同じ名前の xattr を付ける)。HOME は一時ディレクトリに向ける。
# find -xattrname は BSD find にしか無いので macOS でだけ動く。
set -u

script="$(cd "$(dirname "$0")/.." && pwd)/home/scripts/tm-exclude.sh"
base=$(mktemp -d)
base=$(cd "$base" && pwd -P)
trap 'rm -rf "$base"' EXIT
fail=0

h="$base/home"
mkdir -p "$base/bin" "$h/.config"
cat >"$base/bin/tmutil" <<'EOF'
#!/bin/bash
[ "$1" = addexclusion ] || exit 2
[ -n "${TM_FAIL:-}" ] && exit 1
shift
for p in "$@"; do
    echo "$p" >>"$TM_LOG"
    xattr -w com.apple.metadata:com_apple_backup_excludeItem com.apple.backupd "$p"
done
EOF
chmod +x "$base/bin/tmutil"
export TM_LOG="$base/tm.log"

u=0123abcd-0000-4000-8000-0123456789ab
mkdir -p "$h/.claude/projects/p/memory" "$h/.claude/projects/p/$u" "$h/.claude/cache" "$h/.claude/rules" \
    "$h/.codex/sessions" "$h/Library/Application Support/Claude/Code Cache" \
    "$h/www/main/.git" "$h/www/wt" "$h/www/a/b/deep-wt" "$h/www/main/sub" \
    "$h/www/main/.claude/worktrees/x" "$h/www/main/node_modules/.claude/worktrees" "$h/other/wt"
touch "$h/.claude/projects/p/$u.jsonl" "$h/.claude/settings.json" \
    "$h/.codex/thread_history_9.sqlite" "$h/.codex/thread_history_9.sqlite-wal" "$h/.codex/logs_3.sqlite" \
    "$h/.codex/memories_1.sqlite" "$h/.codex/memories_1.sqlite-wal" "$h/.codex/state_5.sqlite" "$h/.codex/config.toml"
for w in www/wt www/a/b/deep-wt other/wt; do echo "gitdir: /r/.git/worktrees/$(basename "$w")" >"$h/$w/.git"; done
echo "gitdir: ../.git/modules/sub" >"$h/www/main/sub/.git"
echo "ROOTS=\"$h/www\"" >"$h/.config/tm-exclude.env"

# 呼び出し元の ROOTS などを持ち込まない (持ち込むと実ディレクトリを走査して本物の xattr を付ける)
run() { : >"$TM_LOG"; env -u ROOTS -u TM_EXCLUDE_CONFIG HOME="$h" PATH="$base/bin:$PATH" "$@" bash "$script" >/dev/null; }
has() { grep -qxF "$h/$1" "$TM_LOG" || { echo "FAIL: not excluded: $1"; fail=1; }; }
hasnt() { grep -qxF "$h/$1" "$TM_LOG" && { echo "FAIL: excluded: $1"; fail=1; }; }

run || { echo "FAIL: exit $?"; fail=1; }
has .claude/cache
has ".claude/projects/p/$u.jsonl"
has ".claude/projects/p/$u"
has "Library/Application Support/Claude/Code Cache"
has .codex/sessions
has .codex/thread_history_9.sqlite
has .codex/thread_history_9.sqlite-wal
has .codex/logs_3.sqlite
has www/wt
has www/a/b/deep-wt
has www/main/.claude/worktrees
hasnt .claude/projects/p/memory
hasnt .claude/rules
hasnt .claude/settings.json
hasnt .codex/memories_1.sqlite
hasnt .codex/memories_1.sqlite-wal
hasnt .codex/state_5.sqlite
hasnt .codex/config.toml
hasnt www/main
hasnt www/main/sub
hasnt www/main/node_modules/.claude/worktrees
hasnt other/wt

# 2 回目は印の付いたものを渡さない
run
[ -s "$TM_LOG" ] && { echo "FAIL: second run re-excluded:"; cat "$TM_LOG"; fail=1; }

# 作り直されたら付け直す
rm -rf "$h/.claude/cache" && mkdir "$h/.claude/cache"
run
has .claude/cache

# 環境変数の ROOTS が設定ファイルに勝つ
run ROOTS="$h/other"
has other/wt

# ROOTS が無ければ worktree は探さない
mkdir "$h/www/wt2" && echo "gitdir: /r/.git/worktrees/wt2" >"$h/www/wt2/.git"
rm "$h/.config/tm-exclude.env"
run
hasnt www/wt2

# tmutil が失敗したら exit 1
rm -rf "$h/.claude/cache" && mkdir "$h/.claude/cache"
run TM_FAIL=1 && { echo "FAIL: tmutil failure not reported"; fail=1; }

[ "$fail" = 0 ] && echo "ok"
exit "$fail"
