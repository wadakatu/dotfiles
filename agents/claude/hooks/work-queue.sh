#!/bin/bash
#
# 作業キュー: 留守中に任された仕事 (open issue の全件など) を、全件に行き先が付くまでエージェントを止めない。
#
# 止まる判定をモデルの印象 (「見た分は全部判断待ちだった」「要約の Next Step が最終報告だった」) に任せると、
# 全体の数分の 1 で止まる。全体の残りを会話の外のファイルに持ち、Stop hook がそれを数えて差し戻す。
#
# キューは 1 セッション 1 ファイル、1 行 1 件 `id<TAB>state<TAB>note<TAB>title`。
#   state: todo (未振り分け) / ready (今できる) は残り。done / decision (人の判断待ち) / external (外部待ち) /
#          skip (見送り) は行き先が付いたもので、note (理由・PR の URL など) が要る。
#
# 使い方 (sid はセッション ID):
#   work-queue.sh init <sid>            stdin の `id<TAB>title` を todo で足す (既にある id は足さない)
#   work-queue.sh set <sid> <id> <state> [note]
#   work-queue.sh status <sid>
#   work-queue.sh next <sid> [n]        ready を先に、次に todo を n 件 (既定 5)
#   work-queue.sh off <sid>             キューを外す (以後 hook は何もしない)
#   work-queue.sh drain <sid> [off|status|<gh issue list の引数>...]   /drain skill の入口
# hook (stdin は hook の JSON):
#   hook-stop (Stop) / hook-ask (PreToolUse: AskUserQuestion) / hook-context (SessionStart: compact|resume) /
#   hook-prompt (UserPromptSubmit)
#
# 全部止めるには `touch "<STATE_ROOT>/work-queue/BRAKE"` (STATE_ROOT の既定は ~/Library/Application Support)。
set -u
export LC_ALL=en_US.UTF-8

ROOT="${STATE_ROOT:-$HOME/Library/Application Support}/work-queue"
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
# 進まないまま差し戻す回数の上限。超えたら停止を許してカードに知らせる。
STALL_MAX=3
# gh issue list の上限。取れた件数がこれと同じなら取りこぼしがありうるので失敗させる。
ISSUE_LIMIT=2000

die() { echo "work-queue: $*" >&2; exit 1; }

valid_sid() { case $1 in '' | *[!A-Za-z0-9_-]*) return 1 ;; esac; }

queue() { echo "$ROOT/$1.tsv"; }

# 状態ごとの件数を `todo ready done decision external skip` の順に 1 行で出す。
counts() {
    awk -F'\t' '{ c[$2]++ } END { printf "%d %d %d %d %d %d\n", c["todo"], c["ready"], c["done"], c["decision"], c["external"], c["skip"] }' "$1"
}

cmd_status() {
    local f
    f=$(queue "$1")
    [ -f "$f" ] || die "no queue for $1"
    awk -F'\t' '
        { n++; c[$2]++; if ($2 == "decision") d = d sprintf("  - %s: %s\n", $1, $3) }
        END {
            printf "全 %d 件: todo %d / ready %d / done %d / decision %d / external %d / skip %d\n", n, c["todo"], c["ready"], c["done"], c["decision"], c["external"], c["skip"]
            if (d != "") printf "判断待ち (decision):\n%s", d
        }' "$f"
}

cmd_next() {
    local f
    f=$(queue "$1")
    [ -f "$f" ] || die "no queue for $1"
    { awk -F'\t' -v OFS='\t' '$2 == "ready" { print $1, $2, $4 }' "$f"
      awk -F'\t' -v OFS='\t' '$2 == "todo" { print $1, $2, $4 }' "$f"; } | head -n "${2:-5}"
}

cmd_init() {
    local f tmp
    f=$(queue "$1")
    mkdir -p "$ROOT"
    [ -f "$f" ] || : >"$f" || die "cannot write $f"
    tmp=$(mktemp "$f.XXXXXX") || die "cannot write $f"
    { { cat "$f"
      tr -d '\r' | awk -F'\t' -v OFS='\t' 'FILENAME == ARGV[1] { seen[$1] = 1; next } $1 != "" && !seen[$1]++ { print $1, "todo", "", $2 }' "$f" -
    } >"$tmp" && mv "$tmp" "$f"; } || die "cannot write $f"
    # 足した後に残りがあれば、前回の「全件終えた」の印は無効。
    rm -f "$ROOT/$1.final" "$ROOT/$1.armed"
}

cmd_set() {
    local sid=$1 id=${2:-} state=${3:-} note=${4:-} f tmp
    f=$(queue "$sid")
    [ -f "$f" ] || die "no queue for $sid"
    case $state in
        todo | ready) ;;
        done | decision | external | skip) [ -n "$note" ] || die "state $state needs a note (reason, PR URL, ...)" ;;
        *) die "unknown state: $state (todo ready done decision external skip)" ;;
    esac
    awk -F'\t' -v id="$id" '$1 == id { found = 1 } END { exit !found }' "$f" || die "unknown id: $id"
    note=$(printf '%s' "$note" | tr '\t\n\r' '   ')
    # ponytail: 書き込みは mv で原子的だが、同時の set は後勝ちで片方が消える。set を並列で呼ぶ使い方になったら mkdir のロックを足す。
    tmp=$(mktemp "$f.XXXXXX") || die "cannot write $f"
    # note は -v で渡すと awk が \n などを展開して TSV が崩れるので、環境変数で渡す。
    { WQ_NOTE=$note awk -F'\t' -v OFS='\t' -v id="$id" -v s="$state" '$1 == id { $2 = s; $3 = ENVIRON["WQ_NOTE"] } { print }' "$f" >"$tmp" &&
        mv "$tmp" "$f"; } || die "cannot write $f"
}

cmd_off() {
    local f
    f=$(queue "$1")
    if [ -f "$f" ]; then mv "$f" "$f.off" || die "cannot move $f"; fi
    rm -f "$ROOT/$1.final" "$ROOT/$1.stall" "$ROOT/$1.armed"
}

cmd_drain() {
    local sid=$1 n
    shift
    case "${1:-}" in
        off) cmd_off "$sid"; echo "作業キューを外しました。"; return ;;
        status) cmd_status "$sid"; return ;;
    esac
    local list
    local list limit=$ISSUE_LIMIT a
    # --search は GitHub の検索 API を通り、1000 件で打ち切られる。
    for a in "$@"; do case $a in -S | --search | --search=*) limit=1000 ;; esac; done
    # title に URL を添える。-R で別リポを指したときも、compact の後に対象を取り違えない。
    list=$(gh issue list --state open -L "$ISSUE_LIMIT" "$@" --json number,title,url --jq '.[] | [.number, .title + "  " + .url] | @tsv') ||
        die "gh issue list failed"
    n=$(printf '%s' "$list" | grep -c .)
    [ "$n" -lt "$limit" ] || die "got $n issues = the limit $limit; some may be missing. Narrow it with gh issue list arguments"
    printf '%s\n' "$list" | cmd_init "$sid" || exit 1
    cmd_status "$sid"
}

# 残り (todo + ready) の件数。キューが無い・BRAKE なら空。
remaining() {
    local f
    f=$(queue "$1")
    [ -f "$f" ] && [ ! -e "$ROOT/BRAKE" ] || return 0
    awk -F'\t' '$2 == "todo" || $2 == "ready" { n++ } END { print n + 0 }' "$f"
}

orca_card() { # orca_card <コメント> [needs-decision]
    [ -n "${ORCA_WORKTREE_ID:-}" ] || return 0
    if [ -n "${2:-}" ]; then
        orca worktree set --worktree current --workspace-status "$2" --unread --comment "$1" --json >/dev/null 2>&1
    else
        orca worktree set --worktree current --unread --comment "$1" --json >/dev/null 2>&1
    fi || true
}

block() { jq -n --arg r "$1" '{decision: "block", reason: $r}'; }

hook_stop() {
    local input sid f rest todo ready ndone decision external skip total ck prev cnt
    input=$(cat)
    sid=$(jq -r '.session_id // empty' <<<"$input")
    valid_sid "$sid" || exit 0
    [ -e "$ROOT/BRAKE" ] && exit 0
    f=$(queue "$sid")

    if [ ! -f "$f" ]; then
        [ -f "$ROOT/$sid.armed" ] || exit 0
        if [ -s "$ROOT/$sid.armed" ]; then
            rm -f "$ROOT/$sid.armed"
            exit 0
        fi
        echo blocked >"$ROOT/$sid.armed"
        block "留守中に全件を任される依頼なら、止まる前に全件を作業キューに入れてから続けてください: \`$SELF drain $sid\`（open issue を全部入れる。gh issue list の絞り込みは後ろに足す）。キューにあるうちは、全件に行き先が付くまで止まれません。留守番の依頼でなければ、このまま止まってかまいません。"
        exit 0
    fi
    rm -f "$ROOT/$sid.armed"

    # バックグラウンドの作業が終われば起こされるので、ここで差し戻さない (配列でもオブジェクトでも空なら 0)。
    [ "$(jq '(.background_tasks // []) | length' <<<"$input" 2>/dev/null || echo 0)" = 0 ] || exit 0

    read -r todo ready ndone decision external skip <<<"$(counts "$f")"
    rest=$((todo + ready))
    total=$((rest + ndone + decision + external + skip))

    if [ "$rest" -eq 0 ]; then
        rm -f "$ROOT/$sid.stall"
        [ -e "$ROOT/$sid.final" ] && exit 0
        : >"$ROOT/$sid.final"
        [ "$decision" -gt 0 ] && orca_card "キュー完了: 判断待ち $decision 件" needs-decision
        block "作業キューの全 $total 件に行き先が付きました。最終報告に \`$SELF status $sid\` の出力を貼ってください。判断待ち (decision) があれば、AskUserQuestion 1 回にまとめて聞いてください。"
        exit 0
    fi
    rm -f "$ROOT/$sid.final"

    # 差し戻してもキューが変わらないなら、続けても進まない。STALL_MAX 回までで止めて人に知らせる。
    ck=$(cksum <"$f" | awk '{ print $1 }')
    prev='' cnt=0
    [ -f "$ROOT/$sid.stall" ] && read -r prev cnt <"$ROOT/$sid.stall"
    if [ "$prev" = "$ck" ]; then cnt=$((cnt + 1)); else cnt=1; fi
    echo "$ck $cnt" >"$ROOT/$sid.stall"
    if [ "$cnt" -gt "$STALL_MAX" ]; then
        orca_card "キューが進まない: 残り $rest 件"
        exit 0
    fi

    block "作業キューは全 $total 件中、未振り分け (todo) $todo 件・今できる (ready) $ready 件が残っています。最終報告や質問に切り替えず、次の件を続けてください。人の判断が要る件は聞かずに decision にして note に書き、次へ進みます。
次の候補 (id / state / title):
$(cmd_next "$sid" 3)
状態の更新: \`$SELF set $sid <id> <todo|ready|done|decision|external|skip> \"<note>\"\`（done 以下は note 必須）。全体は \`$SELF status $sid\`。"
}

hook_ask() {
    local sid rest
    sid=$(jq -r '.session_id // empty')
    valid_sid "$sid" || exit 0
    rest=$(remaining "$sid")
    [ -n "$rest" ] && [ "$rest" -gt 0 ] || exit 0
    jq -n --arg r "作業キューに未処理が $rest 件あります。この質問は、該当の件を \`$SELF set $sid <id> decision \"<聞きたいこと>\"\` で decision にして次へ進んでください。質問は全件を終えた後に AskUserQuestion 1 回にまとめます。" \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
}

hook_context() {
    local sid f
    sid=$(jq -r '.session_id // empty')
    valid_sid "$sid" || exit 0
    f=$(queue "$sid")
    [ -f "$f" ] && [ ! -e "$ROOT/BRAKE" ] || exit 0
    echo "## 作業キュー (セッション $sid)"
    echo "残作業の正はこのキューです。会話の要約にある Pending Tasks / Next Step は全体の残りではありません。"
    cmd_status "$sid"
    echo "次の候補 (id / state / title):"
    cmd_next "$sid" 5
    echo "状態の更新: \`$SELF set $sid <id> <state> \"<note>\"\`、全体: \`$SELF status $sid\`、次: \`$SELF next $sid\`"
}

# 留守番の依頼に見える語。誤検知の代償は差し戻し 1 回なので、広めに取る。
AWAY_WORDS="出かけ|留守|止まらず|止まらない|可能な限り|全件|寝る|while I('|’| a)?m (away|out)|without stopping|all (of )?the (open )?issues"

hook_prompt() {
    local input sid
    input=$(cat)
    sid=$(jq -r '.session_id // empty' <<<"$input")
    valid_sid "$sid" || exit 0
    [ -f "$(queue "$sid")" ] && exit 0
    jq -r '.prompt // ""' <<<"$input" | grep -Eiq "$AWAY_WORDS" || exit 0
    mkdir -p "$ROOT"
    : >"$ROOT/$sid.armed"
    # AskUserQuestion より先に作れるよう、コマンドをこのターンの文脈に入れる (hook-ask はキューができるまで止めない)。
    echo "留守中に全件を任される依頼なら、最初に \`$SELF drain $sid\` で open issue を全件作業キューに入れてから始めてください（gh issue list の絞り込みは後ろに足す）。キューにあるうちは、全件に行き先が付くまで止まれず、質問は最後に 1 回にまとめます。留守番の依頼でなければ無視してください。"
}

cmd=${1:-}
[ $# -gt 0 ] && shift
case $cmd in
    hook-stop) hook_stop ;;
    hook-ask) hook_ask ;;
    hook-context) hook_context ;;
    hook-prompt) hook_prompt ;;
    remaining) valid_sid "${1:-}" || exit 0; remaining "$1" ;;
    init | set | status | next | off | drain)
        valid_sid "${1:-}" || die "invalid session id: ${1:-} (letters, digits, _ and - only)"
        "cmd_$cmd" "$@"
        ;;
    *) die "usage: $(basename "$0") init|set|status|next|off|drain <sid> ... | hook-stop|hook-ask|hook-context|hook-prompt" ;;
esac
