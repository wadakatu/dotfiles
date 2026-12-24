#!/bin/sh
# agents/claude/hooks/branch-guard.sh の判定を確かめる。CI (.github/workflows/nix.yml) と手元で回す。
#   sh tests/branch-guard.sh
set -u

hook="$(cd "$(dirname "$0")/.." && pwd)/agents/claude/hooks/branch-guard.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

gitc() { git -c user.name=t -c user.email=t@example.invalid "$@"; }
# 保護ブランチの判定の fixture は linked worktree にする（主 checkout の判定に掛からない）
git init -q -b base "$tmp/repo"
gitc -C "$tmp/repo" commit -q --allow-empty -m init
git -C "$tmp/repo" worktree add -q -b main "$tmp/on-main"
git -C "$tmp/repo" worktree add -q -b feature "$tmp/on-feature"

fail=0
check() { # check <want exit> <cwd> <command> [session root, default cwd]
  got=$(jq -nc --arg c "$3" --arg d "$2" '{tool_input: {command: $c}, cwd: $d}' \
    | CLAUDE_PROJECT_DIR=${4:-$2} sh "$hook" 2>/dev/null; echo $?)
  if [ "$got" != "$1" ]; then
    echo "FAIL want=$1 got=$got cwd=$2 root=${4:-$2}: $3"
    fail=1
  fi
}
check_codex() { # check_codex <want exit> <cwd> <command>: Codex の payload。CLAUDE_PROJECT_DIR は継いだだけ
  got=$(jq -nc --arg c "$3" --arg d "$2" '{tool_input: {command: $c}, cwd: $d, turn_id: "t"}' \
    | CLAUDE_PROJECT_DIR=$tmp sh "$hook" 2>/dev/null; echo $?)
  if [ "$got" != "$1" ]; then
    echo "FAIL(codex) want=$1 got=$got cwd=$2: $3"
    fail=1
  fi
}

main=$tmp/on-main
feat=$tmp/on-feature

check 2 "$main" 'git commit -m x'
check 2 "$feat" "git -C $main commit -m x"
check 2 "$feat" "git -C $main -c user.name=x commit -m x"
check 2 "$feat" 'git push origin main'
check 2 "$feat" "git -C $feat push origin main"
check 2 "$feat" 'git -c push.default=current push origin HEAD:dev'
check 2 "$feat" 'git --no-pager push origin feature:master'
check 2 "$feat" 'git push origin HEAD:refs/heads/dev'
check 2 "$feat" 'git push origin refs/heads/main'
check 0 "$feat" 'git push origin HEAD:refs/heads/feature'
check 0 "$feat" 'git commit -m x'
check 0 "$feat" "git -C $feat push origin feature"
# -C の前に別のオプションがあっても、cwd ではなく -C の先で判定する
check 0 "$main" "git -c user.name=x -C $feat commit -m x"
check 0 "$main" "git --no-pager -C $feat commit -m x"
check 2 "$feat" "git --no-pager -c user.name=x -C $main commit -m x"
check 2 "$main" 'git -c "user.name=Alice&Bob" commit -m x'
check 2 "$main" 'git -c "core.commentChar=;" commit -m x'
# detached HEAD でも、保護ブランチを名指しする push は止める（commit は止めない）
git -C "$feat" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
git -C "$feat" worktree add -q --detach "$tmp/detached"
det=$tmp/detached
check 2 "$det" 'git push origin HEAD:main'
check 2 "$feat" "git -C $det push origin HEAD:refs/heads/dev"
check 0 "$det" 'git push origin HEAD:refs/heads/feature'
check 0 "$det" 'git commit -m x'
check 0 "$main" 'git log --oneline'
check 0 "$main" "git -C $main status"
# 先頭の `cd <絶対パス> && …` だけは cd 先で判定する
check 0 "$main" "cd $feat && git add -A && git commit -m x"
check 0 "$main" "  cd \"$feat\" && git commit -m x"
check 0 "$main" "cd $tmp && git -C on-feature commit -m x"
check 2 "$main" "cd $tmp && git -C on-main commit -m x"
check 2 "$feat" "cd $main && git commit -m x"
check 2 "$main" "cd $feat && git push origin HEAD:main"
# それ以外の形は、これまでどおりセッションの cwd で判定する
check 2 "$main" "(cd $feat); git commit -m x"
check 2 "$main" "false && cd $feat; git commit -m x"
check 2 "$main" "cd $feat | cat; git commit -m x"
check 2 "$main" "W=$main; (W=$feat); cd \"\$W\"; git commit -m x"
check 2 "$main" "cd $feat; git commit -m x"
check 2 "$main" "cd $feat && true || git commit -m x"
check 2 "$main" "cd $feat && sleep 1 & git commit -m x"
check 2 "$main" "cd $feat && git commit -m x & git push"
check 2 "$main" "cd $feat && git -c color.ui=false& git commit -m x"
check 0 "$main" "cd $feat && git add -A 2>&1 && git commit -m x >/dev/null 2>&1"
check 2 "$main" "cd $feat && git switch main && git commit -m x"
check 2 "$main" "cd $feat && git branch -M main && git commit -m x"
check 2 "$main" "cd $feat && git commit -m x && cd $main && git commit -m y"
check 2 "$main" "cd $tmp/missing && git commit -m x; git commit -m y"
# セッションの根と別のリポの主 checkout では commit・switch・checkout <branch> を止める
git init -q -b work "$tmp/other"
gitc -C "$tmp/other" commit -q --allow-empty -m init
git -C "$tmp/other" branch topic
oth=$tmp/other
check 0 "$oth" 'git commit -m x'
check 0 "$oth" 'git switch topic'
check 2 "$feat" "git -C $oth commit -m x"
check 2 "$feat" "git -C $oth switch topic"
check 2 "$feat" "git -C $oth checkout topic"
check 2 "$feat" "git -C $oth checkout -b new"
check 2 "$feat" "cd $oth && git commit -m x"
check 2 "$feat" "cd $oth; git add -A; git commit -m x"
check 2 "$feat" "git -C $tmp -C other commit -m x"
check 0 "$feat" "git -C $oth checkout -- file"
check 0 "$feat" "git -C $oth checkout no-such-path"
check 0 "$feat" "git -C $oth push origin work"
check 0 "$feat" "git -C $oth log -1"
check 0 "$oth" "git -C $feat commit -m x"
check 0 "$oth" "git -C $feat switch topic"
# セッションの根がリポの外なら、どの主 checkout も「よそ」
check 2 "$tmp" "git -C $oth commit -m x"
check 0 "$tmp" "git -C $feat commit -m x"
# allowProtected のリポは免除
git init -q -b main "$tmp/allowed"
git -C "$tmp/allowed" config branchguard.allowProtected true
check 0 "$feat" "git -C $tmp/allowed commit -m x"
# Codex は CLAUDE_PROJECT_DIR を持たず、cwd がセッションの根
check_codex 0 "$oth" 'git commit -m x'
check_codex 2 "$feat" "git -C $oth commit -m x"
# heredoc の本文に git commit を書くだけのコマンドは通す
check 0 "$main" "cat > $tmp/note.md <<'EOF'
git commit -m x
EOF"
check 0 "$feat" "cat > $tmp/note.md <<'EOF'
git -C $oth commit -m y
EOF"
check 0 "$feat" "gh issue create --body \"\$(cat <<'EOF'
run git -C $oth switch topic
EOF
)\""
check 0 "$main" "cat <<-'EOF' | tee $tmp/n.md
	git commit -m x
	EOF"
# 本文を実行しうる形は従来どおり本文も見る
check 2 "$main" "cat > $tmp/s.sh <<'EOF'
git commit -m x
EOF
sh $tmp/s.sh"
check 2 "$main" "bash <<'EOF'
git commit -m x
EOF"
check 2 "$feat" "cat <<'EOF' | sh
git -C $oth commit -m x
EOF"
check 2 "$main" "git commit -F - <<'EOF'
msg
EOF"
check 2 "$feat" "git -C $oth commit -m \"\$(cat <<'EOF'
msg
EOF
)\""
# Codex の指摘から: 展開される本文・終端の無い heredoc・絶対パスのシェル・-- だけの checkout・免除リポとの混在
check 2 "$main" 'cat <<EOF
$(git commit -m x)
EOF'
check 2 "$main" "cat <<'END-DOC'
text
END-DOC
git commit -m x"
check 2 "$main" "cat <<'EOF'
text
git commit -m x"
check 2 "$feat" "cat <<'EOF' | /bin/sh
git -C $oth commit -m x
EOF"
check 2 "$feat" "git -C $oth checkout topic --"
check 2 "$feat" "git -C $tmp/allowed status
git -C $oth commit -m x"
msg=$(jq -nc --arg c "git -C $oth commit -m x" --arg d "$feat" '{tool_input: {command: $c}, cwd: $d}' \
  | CLAUDE_PROJECT_DIR=$feat sh "$hook" 2>&1 >/dev/null)
case $msg in
  *"worktree add"*) ;;
  *) echo "FAIL message lacks worktree add: $msg"; fail=1 ;;
esac
# 止めたときは git -C での書き直しを案内する
msg=$(jq -nc --arg c 'git commit -m x' --arg d "$main" '{tool_input: {command: $c}, cwd: $d}' \
  | CLAUDE_PROJECT_DIR=$main sh "$hook" 2>&1 >/dev/null)
case $msg in
  *"git -C"*) ;;
  *) echo "FAIL message lacks git -C: $msg"; fail=1 ;;
esac

[ "$fail" = 0 ] && echo "branch-guard: all checks passed"
exit "$fail"
