#!/usr/bin/env bash
# /merge が使う turns.sh の分類を偽の gh で確かめ、マージの権限が確認画面を通る形のままかを見る。
set -u

root=$(cd "$(dirname "$0")/.." && pwd)
script="$root/agents/claude/skills/merge/turns.sh"
base=$(mktemp -d) || exit 1
trap 'rm -rf "$base"' EXIT
fail=0
check() { # check <説明> <コマンド...>
    if ! "${@:2}" >/dev/null 2>&1; then echo "FAIL $1"; fail=1; fi
}

mkdir -p "$base/bin"
export FAKE="$base/fake" MERGE_HOLD_FILE="$base/hold" MERGE_RECHECK_WAIT=0
mkdir -p "$FAKE"
cat >"$base/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
    "api user"*) echo me ;;
    *search/issues*) echo "$*" >>"$FAKE/calls"; jq -r .id "$FAKE/all.jsonl" ;;
    *"nodes(ids:"*)
        # 頼まれた ID の分だけを返す。after 回 (無ければ 1 回) 聞かれた後は then の値に変える (GitHub の計算が終わった)。
        # 本物と同じく、25 本を超える束は断る。error があれば、その ID を含む束も断る。
        printf '%s\n' "$@" | sed -n 's/^ids\[\]=//p' >"$FAKE/req.$$"
        [ "$(wc -l <"$FAKE/req.$$")" -le 25 ] && ! grep -qxFf "$FAKE/error" "$FAKE/req.$$" || { echo "Resource limits for this query exceeded" >&2; exit 1; }
        jq -c --rawfile req "$FAKE/req.$$" --rawfile asked "$FAKE/asked" 'select(.id | IN($req | split("\n")[]))
            | . as $pr | if ([$asked | split("\n")[] | select(. == $pr.id)] | length) >= (.after // 1) then . + .then else . end' "$FAKE/all.jsonl"
        cat "$FAKE/req.$$" >>"$FAKE/asked" ;;
    *) exit 1 ;;
esac
GH
chmod +x "$base/bin/gh"
export PATH="$base/bin:$PATH"
: >"$FAKE/error"
: >"$FAKE/asked"

# pr <番号> <jq で当てる変更>: 押すだけの PR を元に、変えたい所だけ変える
pr() {
    jq -cn --argjson n "$1" '{id: "ID\($n)", number: $n, title: "t\($n)", body: "", isDraft: false, mergeable: "MERGEABLE",
        mergeStateStatus: "CLEAN", reviewDecision: null, createdAt: "2026-01-0\($n % 9 + 1)T00:00:00Z", baseRefName: "main",
        headRefOid: "sha\($n)", additions: 1, deletions: 2,
        repository: {nameWithOwner: "o/a", viewerPermission: "WRITE", viewerDefaultMergeMethod: "MERGE", owner: {login: "o"}, defaultBranchRef: {name: "main"}},
        reviewRequests: {totalCount: 0}, latestReviews: {nodes: []},
        commits: {nodes: [{commit: {statusCheckRollup: {state: "SUCCESS"}}}]}}' | jq -c "$2"
}
has() { grep -qxF -- "$1" "$base/out"; }
# macOS の awk と uniq は、日本語のロケールで違う文字列を同じとみなすことがあるので、C で比べる。
turn() { [ "$(LC_ALL=C awk -F'\t' -v n="$1" '$3 == n { print $1 }' "$base/out")" = "$2" ]; } # turn <番号> <番>

{
    pr 1 '.latestReviews.nodes = [{state: "APPROVED", author: {login: "alice", __typename: "User"}}, {state: "COMMENTED", author: {login: "bob", __typename: "User"}}]'
    pr 2 '.isDraft = true'
    pr 3 '.baseRefName = "feat/parent"'
    pr 4 '.mergeable = "CONFLICTING" | .mergeStateStatus = "DIRTY"'
    pr 5 '.mergeStateStatus = "UNSTABLE" | .commits.nodes[0].commit.statusCheckRollup.state = "FAILURE"'
    pr 6 '.mergeStateStatus = "BLOCKED" | .commits.nodes[0].commit.statusCheckRollup.state = "PENDING"'
    pr 7 '.mergeStateStatus = "BLOCKED" | .reviewDecision = "REVIEW_REQUIRED" | .reviewRequests.totalCount = 1'
    pr 8 '.mergeStateStatus = "BLOCKED" | .reviewDecision = "REVIEW_REQUIRED" | .latestReviews.nodes = [{state: "COMMENTED", author: {login: "copilot", __typename: "Bot"}}]'
    pr 9 '.mergeStateStatus = "BLOCKED" | .reviewDecision = "REVIEW_REQUIRED" | .latestReviews.nodes = [{state: "COMMENTED", author: {login: "bob", __typename: "User"}}]'
    pr 10 '.mergeStateStatus = "BLOCKED" | .reviewDecision = "CHANGES_REQUESTED"'
    pr 11 '.mergeStateStatus = "BEHIND"'
    pr 12 '.repository.nameWithOwner = "o/prod"'
    pr 13 '.mergeStateStatus = "BLOCKED" | .reviewDecision = "REVIEW_REQUIRED" | .repository.owner.login = "me" | .repository.nameWithOwner = "me/x"'
    pr 14 '.mergeable = "UNKNOWN" | .mergeStateStatus = "UNKNOWN" | .then = {mergeable: "MERGEABLE", mergeStateStatus: "CLEAN"}'
    pr 15 '.mergeable = "UNKNOWN" | .mergeStateStatus = "UNKNOWN"'
    pr 16 '.repository.viewerDefaultMergeMethod = "SQUASH" | .title = "a\tb" | .body = "## 概要\nRefs #98\n先に入力を検査する\n- o/b#99 を先に apply する\r\nhttps://github.com/o/b/pull/7 がマージされたら押す\n#5 の後\n#6 の後"'
    pr 17 '.commits.nodes[0].commit.statusCheckRollup = null'
    pr 18 '.mergeStateStatus = "BLOCKED"'
    pr 19 '.repository.viewerPermission = "READ" | .repository.nameWithOwner = "oss/x"'
    # 初回も取り直しも、1 束 (25 本) を超える数にする。base が動いた直後は、全部が計算中になる
    for n in $(seq 101 129); do pr "$n" '.baseRefName = "feat/parent" | .mergeable = "UNKNOWN" | .then = {mergeable: "MERGEABLE"}'; done
    pr 130 '.mergeable = "UNKNOWN" | .mergeStateStatus = "UNKNOWN" | .after = 3 | .then = {mergeable: "MERGEABLE", mergeStateStatus: "CLEAN"}'
} >"$FAKE/all.jsonl"
printf '# 注記\nO/Prod\tマージで本番に反映\n' >"$MERGE_HOLD_FILE" # GitHub の返す名前 (o/prod) と大文字小文字を変えておく

bash "$script" >"$base/out" 2>"$base/err"
check "最後まで動く" [ $? = 0 ]
check "押すだけ。方法・行数・承認した人だけを出す" has "$(printf '押すだけ\to/a\t1\tsha1\tmerge\t+1/-2\talice\tt1')"
check "draft" turn 2 下書き
check "base が別の PR のもの" turn 3 積み
check "衝突" turn 4 衝突
check "CI 赤 (必須でないチェックの失敗も)" turn 5 "CI 赤"
check "CI 待ち" turn 6 "CI 待ち"
check "承認待ち" turn 7 承認待ち
check "人に一度も依頼していない (bot のレビューは数えない)" turn 8 依頼なし
check "人がレビュー済みなら、依頼が空でも承認待ち" turn 9 承認待ち
check "変更を求められている" turn 10 指摘対応
check "base に遅れている" turn 11 追従
check "まとめて押さないリポは、理由つきで別枠" turn 12 "別枠(マージで本番に反映)"
check "自分のリポで承認が要るもの" turn 13 "GitHub で押す"
check "計算中だったものは、取り直した状態で出す" turn 14 押すだけ
check "取り直しても計算中" turn 15 "不明(UNKNOWN)"
check "束が 2 つ以上でも全部出る" [ "$(grep -c "$(printf '\t')" "$base/out")" = 49 ]
check "番ごとの本数を最後に出す" grep -qxF '# 積み 30、押すだけ 5、承認待ち 2、CI 待ち 1、CI 赤 1、GitHub で押す 1、下書き 1、不明(BLOCKED) 1、不明(UNKNOWN) 1、依頼なし 1、別枠(マージで本番に反映) 1、指摘対応 1、相手のリポ 1、衝突 1、追従 1' "$base/out"
check "方法はリポの既定、題名のタブは空白にする" has "$(printf '押すだけ\to/a\t16\tsha16\tsquash\t+1/-2\t-\ta b')"
check "ほかの PR との順番に触れた行を添える" has "> - o/b#99 を先に apply する"
check "番号だけの行と、順番の言葉だけの行は添えない" [ "$(grep -cE '^> (Refs|先に入力)' "$base/out")" = 0 ]
check "書き込めないリポの PR は押すだけにしない" turn 19 相手のリポ
check "添えるのは 3 行まで" [ "$(grep -c '^> ' "$base/out")" = 3 ]
check "CI の無いリポ" turn 17 押すだけ
check "理由の分からない BLOCKED は押すだけにしない" turn 18 "不明(BLOCKED)"
check "同じリポの押すだけは、作成の古い順" [ "$(LC_ALL=C awk -F'\t' '$1 == "押すだけ" { printf "%s ", $3 }' "$base/out")" = "1 130 14 16 17 " ]

: >"$FAKE/calls"
bash "$script" o/a o/b >/dev/null 2>&1
check "リポを渡すと、そのリポだけを探す" grep -q 'repo:o/a repo:o/b' "$FAKE/calls"

echo ID120 >"$FAKE/error"
bash "$script" >"$base/out" 2>"$base/err"
check "1 束でも取れなかったら失敗で終わる (欠けた一覧を出さない)" [ $? != 0 ]
check "取れなかったら何も出さない" [ ! -s "$base/out" ]
rm "$FAKE/error"
rm "$MERGE_HOLD_FILE"
bash "$script" >"$base/out" 2>"$base/err"
check "別枠の一覧が無ければ、押すだけに入る" turn 12 押すだけ

# マージは必ず人の確認画面を通す。allow に入っても ask が勝つが、ask から消えると自動モードの判断だけで通りうる。
# shellcheck disable=SC2016
check "gh pr merge は ask、--auto と --admin は deny" jq -e '.permissions
    | (.ask | index("Bash(gh pr merge *)")) and (.deny | index("Bash(gh pr merge *--auto*)") and index("Bash(gh pr merge *--admin*)"))' \
    "$root/agents/claude/settings.json"

[ "$fail" = 0 ] && echo "ok: merge-turns"
exit "$fail"
