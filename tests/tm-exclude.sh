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
    "$h/.codex/sessions" "$h/www/main/.git" "$h/www/wt" "$h/www/main/.claude/worktrees/x" \
    "$h/www/main/node_modules/pkg/.claude/worktrees"
touch "$h/.claude/projects/p/$u.jsonl" "$h/.claude/settings.json" \
    "$h/.codex/thread_history_9.sqlite" "$h/.codex/thread_history_9.sqlite-wal" "$h/.codex/memories_1.sqlite" "$h/.codex/config.toml"
echo "gitdir: elsewhere" >"$h/www/wt/.git"
echo "ROOTS=\"$h/www\"" >"$h/.config/tm-exclude.env"

run() { : >"$TM_LOG"; HOME="$h" PATH="$base/bin:$PATH" bash "$script" >/dev/null || { echo "FAIL: exit $?"; fail=1; }; }
has() { grep -qxF "$h/$1" "$TM_LOG" || { echo "FAIL: not excluded: $1"; fail=1; }; }
hasnt() { grep -qxF "$h/$1" "$TM_LOG" && { echo "FAIL: excluded: $1"; fail=1; }; }

run
has .claude/cache
has ".claude/projects/p/$u.jsonl"
has ".claude/projects/p/$u"
has .codex/sessions
has .codex/thread_history_9.sqlite
has .codex/thread_history_9.sqlite-wal
has www/wt
has www/main/.claude/worktrees
hasnt .claude/projects/p/memory
hasnt .claude/rules
hasnt .claude/settings.json
hasnt .codex/memories_1.sqlite
hasnt .codex/config.toml
hasnt www/main
hasnt www/main/node_modules/pkg/.claude/worktrees

# 2 回目は印の付いたものを渡さない
run
[ -s "$TM_LOG" ] && { echo "FAIL: second run re-excluded:"; cat "$TM_LOG"; fail=1; }

# 作り直されたら付け直す
rm -rf "$h/.claude/cache" && mkdir "$h/.claude/cache"
run
has .claude/cache

# ROOTS が無ければ worktree は探さない
rm -rf "$h/www/wt2" && mkdir "$h/www/wt2" && echo "gitdir: x" >"$h/www/wt2/.git"
rm "$h/.config/tm-exclude.env"
run
hasnt www/wt2

[ "$fail" = 0 ] && echo "ok"
exit "$fail"
