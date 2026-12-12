#!/bin/bash
# agents/claude/hooks/away.sh の判定を確かめる。CI (.github/workflows/nix.yml) と手元で回す。
#   bash tests/away.sh
set -u

script="$(cd "$(dirname "$0")/.." && pwd)/agents/claude/hooks/away.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail=0
check() { # check <説明> <条件の終了コード>
    if [ "$2" -ne 0 ]; then
        echo "FAIL $1"
        fail=1
    fi
}
hook() { # hook <event> [prompt] [session]
    jq -nc --arg e "$1" --arg p "${2:-}" --arg s "${3:-s1}" \
        '{session_id:$s,hook_event_name:$e,prompt:$p,stop_hook_active:true,tool_name:"AskUserQuestion"}' |
        STATE_ROOT="$tmp" HOME="$tmp" bash "$script"
}
cli() { STATE_ROOT="$tmp" HOME="$tmp" CLAUDE_CODE_SESSION_ID=s1 bash "$script" "$@"; }
q="$tmp/away-run/s1/queue.tsv"
blocks() { [ "$(hook Stop | jq -r '.decision // empty')" = block ]; }
reason() { hook Stop | jq -r '.reason // empty'; }
reset() { rm -rf "$tmp/away-run"; }

# 1 実行なしの Stop は通す
out=$(hook Stop); rc=$?
check "1 実行なしの Stop は無出力で exit 0" "$([ -z "$out" ] && [ $rc -eq 0 ]; echo $?)"

# 2 start した直後は差し戻す。reason にキューのパスと件数
printf 'a\tA\nb\tB\nc\tC\n' | cli start >/dev/null
r=$(reason)
check "2 start 後の Stop は block" "$(blocks; echo $?)"
check "2 reason にキューのパス" "$(printf '%s' "$r" | grep -qF "$q"; echo $?)"
check "2 reason に new=3" "$(printf '%s' "$r" | grep -q 'new=3'; echo $?)"

# 3 stop_hook_active が true でも差し戻し続ける
check "3 2 回目の Stop も block" "$(blocks; echo $?)"

# 4 次の 1 件は todo
cli set a pr "https://example.invalid/pr/1" >/dev/null
cli set b blocked "外部待ち" >/dev/null
cli set c todo >/dev/null
check "4 一部が残れば block" "$(blocks; echo $?)"
check "4 次の 1 件は todo の行" "$(reason | grep -q '次の 1 件: todo	c'; echo $?)"

# 5 doing が todo より先
printf 'd\tD\n' | cli start >/dev/null
cli set d doing >/dev/null
check "5 次の 1 件は doing の行" "$(reason | grep -q '次の 1 件: doing	d'; echo $?)"

# 6 全部済みなら最終報告を 1 回求め、2 回目は通す
cli set c done "解決済み" >/dev/null
cli set d pr "https://example.invalid/pr/2" >/dev/null
check "6 全部済みの 1 回目は最終報告の block" "$(reason | grep -q '最終報告'; echo $?)"
out=$(hook Stop)
check "6 2 回目は通す" "$([ -z "$out" ]; echo $?)"

# 7 todo に戻すとまた差し戻す
cli set c todo >/dev/null
check "7 todo に戻すと block" "$(blocks; echo $?)"

# 8 期限切れは最終報告を 1 回、次は通す
echo 1 >"$tmp/away-run/s1/deadline"
check "8 期限切れは最終報告" "$(reason | grep -q '最終報告'; echo $?)"
out=$(hook Stop)
check "8 その次は通す" "$([ -z "$out" ]; echo $?)"

# 9 行を消すと total との差を残りに数える
reset
printf 'a\tA\nb\tB\n' | cli start >/dev/null
cli set a done "x" >/dev/null
cli set b done "x" >/dev/null
awk 'NR==1' "$q" >"$q.tmp" && mv "$q.tmp" "$q"
check "9 行を消すと block" "$(reason | grep -q 'まだ止まらない'; echo $?)"

# 10 知らない状態は残りに数える
reset
printf 'a\tA\n' | cli start >/dev/null
printf 'weird\ta\tA\t\n' >"$q"
check "10 知らない状態は block" "$(reason | grep -q 'まだ止まらない'; echo $?)"

# 11 不正な set は拒否し、キューを変えない
reset
printf 'a\tA\n' | cli start >/dev/null
before=$(cat "$q")
cli set a pr >/dev/null 2>&1; check "11 メモ無しの pr は exit 1" "$([ $? -eq 1 ]; echo $?)"
cli set a bogus x >/dev/null 2>&1; check "11 不正な状態は exit 1" "$([ $? -eq 1 ]; echo $?)"
cli set zzz done x >/dev/null 2>&1; check "11 無い id は exit 1" "$([ $? -eq 1 ]; echo $?)"
check "11 キューは不変" "$([ "$(cat "$q")" = "$before" ]; echo $?)"

# 12 ask は decision にして questions.md に残す
printf '決めてほしいこと\n選択肢 1 と 2\n' | cli ask a >/dev/null
check "12 ask で decision" "$(grep -q '^decision	a' "$q"; echo $?)"
check "12 questions.md に本文" "$(grep -q '選択肢 1 と 2' "$tmp/away-run/s1/questions.md"; echo $?)"

# 13 set - で複数行
reset
printf 'a\tA\nb\tB\n' | cli start >/dev/null
printf 'a\tdone\t理由a\nb\tblocked\t理由b\n' | cli set - >/dev/null
check "13 set - の 1 行目" "$(grep -q '^done	a	A	理由a$' "$q"; echo $?)"
check "13 set - の 2 行目" "$(grep -q '^blocked	b	B	理由b$' "$q"; echo $?)"

# 14 start し直しは重複させず状態を保つ
printf 'a\tA\nc\tC\n' | cli start >/dev/null
check "14 a は 1 行だけ" "$([ "$(grep -c '	a	' "$q")" -eq 1 ]; echo $?)"
check "14 a の状態を保つ" "$(grep -q '^done	a' "$q"; echo $?)"
check "14 total が 3" "$([ "$(cat "$tmp/away-run/s1/total")" = 3 ]; echo $?)"

# 15 空の start は失敗し、Stop は通す
reset
printf '' | cli start >/dev/null 2>&1; check "15 空の start は exit 1" "$([ $? -eq 1 ]; echo $?)"
out=$(hook Stop); check "15 Stop は通す" "$([ -z "$out" ]; echo $?)"

# 16 stop の後は Stop も AskUserQuestion も通す
printf 'a\tA\n' | cli start >/dev/null
cli stop "止めて"
out=$(hook Stop); check "16 stop 後の Stop は通す" "$([ -z "$out" ]; echo $?)"
hook PreToolUse >/dev/null 2>&1; check "16 stop 後の AskUserQuestion は通す" "$?"

# 17 PreToolUse: 実行中で残りあり / 残り 0 / 実行なし
reset
printf 'a\tA\n' | cli start >/dev/null
hook PreToolUse >/dev/null 2>&1; check "17 残りありは exit 2" "$([ $? -eq 2 ]; echo $?)"
cli set a done x >/dev/null
hook PreToolUse >/dev/null 2>&1; check "17 残り 0 は exit 0" "$?"
reset
hook PreToolUse >/dev/null 2>&1; check "17 実行なしは exit 0" "$?"

# 18 SessionStart: 実行中はキューのパスを出す / 実行なしは無出力
out=$(hook SessionStart); check "18 実行なしは無出力" "$([ -z "$out" ]; echo $?)"
printf 'a\tA\n' | cli start >/dev/null
check "18 実行中はキューのパス" "$(hook SessionStart | grep -qF "$q"; echo $?)"

# 19 UserPromptSubmit
check "19 実行中は「まだ有効」" "$(hook UserPromptSubmit 'テストを直して' | grep -q 'まだ有効'; echo $?)"
reset
check "19 留守を告げたら away の助言" "$(hook UserPromptSubmit '今から出かけるので止まらずに進めて' | grep -q 'away'; echo $?)"
out=$(hook UserPromptSubmit 'テストを直して'); check "19 関係ない依頼は無出力" "$([ -z "$out" ]; echo $?)"

# 20 不正な session_id は何も作らない
out=$(hook Stop '' '../x'); rc=$?
check "20 不正な session_id は exit 0" "$([ $rc -eq 0 ] && [ -z "$out" ]; echo $?)"
check "20 ディレクトリを作らない" "$([ ! -e "$tmp/away-run/../x" ] && [ ! -e "$tmp/x" ]; echo $?)"

# 21 別のセッションには効かない
printf 'a\tA\n' | cli start >/dev/null
out=$(hook Stop '' s2); check "21 別セッションの Stop は通す" "$([ -z "$out" ]; echo $?)"

# 22 終わった実行は「実行中」を出さない
reset
printf 'a\tA\n' | cli start >/dev/null
cli set a done x >/dev/null
out=$(hook SessionStart); check "22 済みの実行の SessionStart は無出力" "$([ -z "$out" ]; echo $?)"
out=$(hook UserPromptSubmit 'テストを直して'); check "22 済みの実行の UserPromptSubmit は無出力" "$([ -z "$out" ]; echo $?)"

# 23 set - は改行の無い最終行も、不正な行の後ろも、メモが空の行も適用する
reset
printf 'a\tA\nb\tB\nc\tC\nd\tD\n' | cli start >/dev/null
printf 'zzz\tdone\tx\na\tdone\t理由a\nb\ttodo\t\nc\tdone\t理由c' | cli set - >/dev/null 2>&1
rc=$?
check "23 不正な行があれば exit 1" "$([ $rc -eq 1 ]; echo $?)"
check "23 不正な行の後ろも適用" "$(grep -q '^done	a	A	理由a$' "$q"; echo $?)"
check "23 メモが空の行も適用" "$(grep -q '^todo	b	B' "$q"; echo $?)"
check "23 改行の無い最終行も適用" "$(grep -q '^done	c	C	理由c$' "$q"; echo $?)"

# 24 数字だけの id を数値として比べない
reset
printf '7\tA\n07\tB\n' | cli start >/dev/null
cli set 7 done z >/dev/null
check "24 7 だけが変わる" "$(grep -q '^done	7	' "$q" && grep -q '^new	07	' "$q"; echo $?)"

exit $fail
