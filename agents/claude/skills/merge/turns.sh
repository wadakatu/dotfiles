#!/usr/bin/env bash
# 自分の open PR を、誰の番かで分けて出す。読むだけ。/merge が使う。
#   turns.sh [owner/repo …]   リポを渡さなければ全部
#
# 1 行 1 PR、タブ区切り: 番・リポ・番号・head の SHA・マージ方法・行数・承認した人・題名。
# 「押すだけ」の行の下に、本文のうちほかの PR・issue との順番に触れていそうな行を "> " で最大 3 行添える。
# 済んだ話も混ざるので、外すかどうかは読んで決める。最後の "# " の行は番ごとの本数。
set -euo pipefail

# まとめて押さないリポ。1 行に "owner/repo 理由" (大文字小文字は問わない)。リポの名前が入るので追跡しない。
HOLD_FILE="${MERGE_HOLD_FILE:-$HOME/.config/merge-hold}"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

me=$(gh api user -q .login)
q="is:pr is:open archived:false author:$me"
for r in "$@"; do q="$q repo:$r"; done
gh api -X GET search/issues --paginate -f q="$q" -f sort=created -f per_page=100 -q '.items[].node_id' >"$tmp/ids"
[ -s "$tmp/ids" ] || exit 0

# 25 本ずつ、同時に 4 つ聞く。1 回の本数を増やすと GitHub が Resource limits で断る。
# shellcheck disable=SC2016 # $ids は GraphQL の変数
export TMP_OUT="$tmp" QUERY='query($ids: [ID!]!) { nodes(ids: $ids) { ... on PullRequest {
    id number title body isDraft mergeable mergeStateStatus reviewDecision createdAt baseRefName headRefOid additions deletions
    repository { nameWithOwner viewerPermission viewerDefaultMergeMethod owner { login } defaultBranchRef { name } }
    reviewRequests { totalCount }
    latestReviews(first: 10) { nodes { state author { login __typename } } }
    commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
} } }'
# shellcheck disable=SC2016
sed 's/^/ids[]=/' "$tmp/ids" | xargs -n 25 -P 4 bash -c '
    a=(); for i in "$@"; do a+=(-f "$i"); done
    gh api graphql "${a[@]}" -f query="$QUERY" -q ".data.nodes[]" >"$TMP_OUT/$$.jsonl"' _
cat "$tmp"/*.jsonl >"$tmp/prs"

# マージできるかは、聞かれてから GitHub が計算する。計算中だったものだけ、少し待って取り直す。
# ponytail: 取り直すのは 100 本まで。超えた分は「不明」に残るので、もう一度流せば出る。
ids=()
while IFS= read -r id; do ids+=(-f "ids[]=$id"); done < <(
    jq -r 'select((.isDraft | not) and .mergeable == "UNKNOWN") | .id' "$tmp/prs" | head -n 100)
again='{}'
if [ ${#ids[@]} -gt 0 ]; then
    sleep "${MERGE_RECHECK_WAIT:-8}"
    # shellcheck disable=SC2016
    again=$(gh api graphql "${ids[@]}" -f query='query($ids: [ID!]!) { nodes(ids: $ids) { ... on PullRequest { id mergeable mergeStateStatus } } }' \
        -q '[.data.nodes[] | {(.id): {mergeable, mergeStateStatus}}] | add')
fi

hold='{}'
if [ -f "$HOLD_FILE" ]; then
    hold=$(jq -Rn '[inputs | select(test("^[^#\\s]")) | capture("^(?<repo>\\S+)\\s*(?<why>.*)$") | {(.repo | ascii_downcase): .why}] | add // {}' "$HOLD_FILE")
fi

jq -rs --arg me "$me" --argjson hold "$hold" --argjson again "$again" '
    def turn:
        (.commits.nodes[0].commit.statusCheckRollup.state // "") as $ci
        | .repository.nameWithOwner as $repo
        | if .isDraft then "下書き"
          elif .repository.viewerPermission | IN("ADMIN", "MAINTAIN", "WRITE") | not then "相手のリポ"
          elif .baseRefName != .repository.defaultBranchRef.name then "積み"
          elif .mergeable == "CONFLICTING" then "衝突"
          elif $ci == "FAILURE" or $ci == "ERROR" then "CI 赤"
          elif $ci == "PENDING" or $ci == "EXPECTED" then "CI 待ち"
          elif .reviewDecision == "CHANGES_REQUESTED" then "指摘対応"
          elif .reviewDecision == "REVIEW_REQUIRED" then
              if .repository.owner.login == $me then "GitHub で押す" # 承認できる人が自分しか居ない
              elif .reviewRequests.totalCount == 0 and all(.latestReviews.nodes[]; .author.__typename != "User") then "依頼なし"
              else "承認待ち" end
          elif .mergeStateStatus == "BEHIND" then "追従"
          elif .mergeStateStatus != "CLEAN" and .mergeStateStatus != "HAS_HOOKS" then "不明(\(.mergeStateStatus))"
          elif $hold[$repo | ascii_downcase] then "別枠(\($hold[$repo | ascii_downcase]))"
          else "押すだけ" end;
    def hints:
        [(.body // "") | split("\n")[] | gsub("\\s+"; " ") | sub(" $"; "")
         | select(test("#[0-9]+|/(pull|issues)/[0-9]+"))
         | select(test("先に|の後|後に|あとに|してから|したら|されたら|するまで|までは|待っ|待ち|順(番|に)|マージ前|apply|depends on|blocked by|before|after"; "i"))]
        | .[:3][] | "> " + .[:200];
    map(. + ($again[.id] // {}) | . + {turn: turn})
    | (sort_by(.turn != "押すだけ", .turn, .repository.nameWithOwner, .createdAt)[]
        | ([.turn, .repository.nameWithOwner, (.number | tostring), .headRefOid, (.repository.viewerDefaultMergeMethod | ascii_downcase),
            "+\(.additions)/-\(.deletions)", ([.latestReviews.nodes[] | select(.state == "APPROVED") | .author.login] | join(",") | if . == "" then "-" else . end),
            (.title | gsub("\\s+"; " "))] | join("\t")),
          (if .turn == "押すだけ" then hints else empty end)),
      "# " + (group_by(.turn) | sort_by(-length) | map("\(.[0].turn) \(length)") | join("、"))' "$tmp/prs"
