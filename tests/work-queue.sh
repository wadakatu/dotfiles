#!/usr/bin/env bash
# agents/claude/hooks/work-queue.sh (作業キュー) の判定を確かめる。CI (.github/workflows/nix.yml) と手元で回す。
#   bash tests/work-queue.sh
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
wq="$root/agents/claude/hooks/work-queue.sh"
qg="$root/agents/claude/hooks/question-guard.sh"
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
export STATE_ROOT="$tmp/state"
dir="$STATE_ROOT/work-queue"
mkdir -p "$tmp/bin"
# 偽の orca: 引数を記録し、ps には空の一覧を返す。
cat >"$tmp/bin/orca" <<EOF
#!/bin/sh
echo "\$*" >>"$tmp/orca.log"
echo '{"result":{"worktrees":[]}}'
EOF
chmod +x "$tmp/bin/orca"
export PATH="$tmp/bin:$PATH"
export ORCA_WORKTREE_ID=wt-1
fail=0
S=sess-1

ng() { echo "FAIL $*"; fail=1; }
stop() { # stop <sid> [追加の JSON]
    local x=${2:-}; [ -n "$x" ] || x="{}"
    jq -nc --arg s "$1" "{session_id: \$s, stop_hook_active: false, background_tasks: []} + $x" | bash "$wq" hook-stop
}
hook() { # hook <サブコマンド> <sid> [追加の JSON]
    local x=${3:-}; [ -n "$x" ] || x="{}"
    jq -nc --arg s "$2" "{session_id: \$s} + $x" | bash "$wq" "$1"
}
is_block() { [ "$(jq -r '.decision // empty' <<<"$1" 2>/dev/null)" = block ]; }
reason() { jq -r '.reason' <<<"$1"; }

# 1. キューが無ければ、どの hook も何も出さない。
for h in hook-stop hook-ask hook-context hook-prompt; do
    out=$(hook "$h" none '{prompt: "このテストを直して"}') || ng "$h exits non-zero without a queue"
    [ -z "$out" ] || ng "$h prints without a queue: $out"
done
[ ! -e "$dir/none.armed" ] || ng "unrelated prompt armed"

# 11. 不正なセッション ID は拒否し、hook は何もしない。
printf '1\tx\n' | bash "$wq" init '../x' 2>/dev/null && ng "init accepts ../x"
printf '1\tx\n' | bash "$wq" init 'a b' 2>/dev/null && ng "init accepts a space"
[ -z "$(hook hook-stop '../x')" ] || ng "hook-stop acts on ../x"

# 10. init を 2 回しても重複せず、状態は残る。
printf '1\tone\n2\ttwo\n3\tthree\n' | bash "$wq" init "$S"
bash "$wq" set "$S" 1 ready
printf '1\tone again\n4\tfour\n' | bash "$wq" init "$S"
[ "$(wc -l <"$dir/$S.tsv" | tr -d ' ')" = 4 ] || ng "init duplicates: $(cat "$dir/$S.tsv")"
[ "$(awk -F'\t' '$1 == 1 { print $2 }' "$dir/$S.tsv")" = ready ] || ng "init resets a state"

# 9. set は note の無い終わりの状態・知らない id / state を拒否する。
bash "$wq" set "$S" 2 "done" 2>/dev/null && ng "done without a note accepted"
bash "$wq" set "$S" 99 ready 2>/dev/null && ng "unknown id accepted"
bash "$wq" set "$S" 2 finished x 2>/dev/null && ng "unknown state accepted"
bash "$wq" set "$S" 2 "done" 'https://example.invalid/pr/1' || ng "done with a note rejected"

# 2. todo が残れば差し戻す。理由に件数・候補・sid・コマンドの絶対パス。stop_hook_active でも差し戻す。
out=$(stop "$S")
is_block "$out" || ng "todo left but not blocked: $out"
r=$(reason "$out")
case $r in *"全 4 件"*"todo) 2 件"*"ready) 1 件"*) ;; *) ng "reason lacks counts: $r" ;; esac
case $r in *"$wq set $S"*) ;; *) ng "reason lacks sid or path: $r" ;; esac
case $r in *"1	ready	one"*) ;; *) ng "reason lacks the ready candidate first: $r" ;; esac
case $r in *" off"*) ng "reason mentions off: $r" ;; esac
is_block "$(stop "$S" '{stop_hook_active: true}')" || ng "stop_hook_active lets it stop"

# 6. バックグラウンドの作業があれば差し戻さない (配列・オブジェクトどちらでも)。
[ -z "$(stop "$S" '{background_tasks: [{id: "t", type: "shell"}]}')" ] || ng "blocks with background tasks (array)"
[ -z "$(stop "$S" '{background_tasks: {t: {}}}')" ] || ng "blocks with background tasks (object)"

# 7. BRAKE があれば差し戻さない。
touch "$dir/BRAKE"
[ -z "$(stop "$S")" ] || ng "blocks with BRAKE"
[ -z "$(hook hook-context "$S")" ] || ng "hook-context prints with BRAKE"
[ -z "$(hook hook-ask "$S")" ] || ng "hook-ask denies with BRAKE"
rm -f "$dir/BRAKE"

# 8. hook-ask は残りがあれば deny する。
out=$(hook hook-ask "$S")
[ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ] || ng "hook-ask does not deny: $out"

# 12. question-guard は残りがあれば、疑問符で終わる発言でも差し戻さない。
out=$(jq -nc --arg s "$S" '{session_id: $s, stop_hook_active: false, last_assistant_message: "どうしますか？"}' | bash "$qg")
[ -z "$out" ] || ng "question-guard fires with a queue: $out"

# 5. 変わらないまま 4 回目で停止を許し、カードに未読を付ける。set で数え直す。
rm -f "$dir/$S.stall" "$tmp/orca.log"
bash "$wq" set "$S" 3 ready
is_block "$(stop "$S")" || ng "stall 1 not blocked"
is_block "$(stop "$S")" || ng "stall 2 not blocked"
bash "$wq" set "$S" 3 todo
is_block "$(stop "$S")" || ng "after set 1 not blocked"
is_block "$(stop "$S")" || ng "after set 2 not blocked"
is_block "$(stop "$S")" || ng "after set 3 not blocked"
out=$(stop "$S")
[ -z "$out" ] || ng "stall 4 still blocks: $out"
grep -q -- '--unread --comment キューが進まない: 残り 3 件' "$tmp/orca.log" 2>/dev/null || ng "no orca notice on stall: $(cat "$tmp/orca.log" 2>/dev/null)"

# 3. ready だけが残っても差し戻す。
for i in 3 4; do bash "$wq" set "$S" "$i" skip dup; done
bash "$wq" set "$S" 1 ready
out=$(stop "$S")
is_block "$out" || ng "ready left but not blocked"

# 4. 残りが 0 なら 1 回だけ差し戻し (decision があればカードを Needs decision へ)、2 回目は止まれる。
rm -f "$tmp/orca.log"
bash "$wq" set "$S" 1 decision 'which API? use \n or \t'
out=$(stop "$S")
is_block "$out" || ng "final not blocked once"
case $(reason "$out") in *"$wq status $S"*AskUserQuestion*) ;; *) ng "final reason: $(reason "$out")" ;; esac
grep -q 'needs-decision --unread --comment キュー完了: 判断待ち 1 件' "$tmp/orca.log" 2>/dev/null || ng "no needs-decision on final"
[ -z "$(stop "$S")" ] || ng "final blocks twice"
[ -z "$(hook hook-ask "$S")" ] || ng "hook-ask denies with nothing left"
case $(bash "$wq" status "$S") in *"全 4 件: todo 0 / ready 0 / done 1 / decision 1 / external 0 / skip 2"*"1: which API? use \n or \t"*) ;;
    *) ng "status: $(bash "$wq" status "$S")" ;; esac

# hook-context は compact / resume の後に状態と注意を出す。
case $(hook hook-context "$S") in *"Pending Tasks"*"全 4 件"*) ;; *) ng "hook-context output" ;; esac

# off で外すと hook は何もしない。
bash "$wq" off "$S"
[ -f "$dir/$S.tsv.off" ] || ng "off did not rename"
[ -z "$(hook hook-context "$S")" ] || ng "hook-context after off"

# 13. 留守番の依頼に見える語で armed。キューが無ければ 1 回だけ差し戻し、2 回目は止まれる。
T=sess-2
case $(hook hook-prompt "$T" '{prompt: "出かけるので open issue を止まらずに進めて"}') in *"$wq drain $T"*) ;; *) ng "hook-prompt does not show the command" ;; esac
[ -e "$dir/$T.armed" ] || ng "away prompt not armed"
out=$(stop "$T")
is_block "$out" || ng "armed but not blocked"
case $(reason "$out") in *"$wq drain $T"*) ;; *) ng "armed reason: $(reason "$out")" ;; esac
[ -z "$(stop "$T")" ] || ng "armed blocks twice"
[ ! -e "$dir/$T.armed" ] || ng "armed not cleared"
hook hook-prompt "$T" '{prompt: "Please keep going while I am away"}' >/dev/null
[ -e "$dir/$T.armed" ] || ng "English away prompt not armed"

[ "$fail" = 0 ] && echo ok
exit "$fail"
