#!/bin/bash
#
# 留守番の実行 (away run)。ユーザーが席を外す間、キューに残りがある限りセッションを止めない。
#   引数なし: hook。stdin の JSON の hook_event_name で分ける (Stop / SessionStart / PreToolUse / UserPromptSubmit)。
#   引数あり: エージェントが Bash から打つ CLI (start / set / ask / status / stop)。使い方は skill の away。
# 状態は <STATE_ROOT>/away-run/<session_id>/ (再起動と要約をまたぐ)。
#   queue.tsv  状態<TAB>id<TAB>題名<TAB>メモ。残り: new todo doing / 済み: pr done decision blocked
#   total 開始時の行数 / deadline 期限 (epoch 秒) / reported 最終報告を求めた時の件数 / stopped ユーザーが止めた印
#   questions.md  判断待ちの質問 (decision にした時に追記)
# question-guard.sh と違い stop_hook_active は見ない (同じターンで何度も差し戻すのが目的)。
# ツールを呼ばない空回りは Claude Code の連続 8 回の上限が、長すぎる実行は deadline が止める。
set -u
export LC_ALL=en_US.UTF-8
DONE='pr|done|decision|blocked'
me="$HOME/.claude/hooks/away.sh"

die() { echo "away: $*" >&2; exit 1; }

if [ $# -eq 0 ]; then
    input=$(cat)
    sid=$(jq -r '.session_id // empty' <<<"$input")
    event=$(jq -r '.hook_event_name // empty' <<<"$input")
else
    sid=${CLAUDE_CODE_SESSION_ID:-}
fi
case "$sid" in '' | *[!A-Za-z0-9_-]*) [ $# -eq 0 ] && exit 0; die "CLAUDE_CODE_SESSION_ID が無い" ;; esac
dir="${STATE_ROOT:-$HOME/Library/Application Support}/away-run/$sid"
q="$dir/queue.tsv"

active() { [ -s "$q" ] && [ ! -e "$dir/stopped" ]; }
running() { active && [ "$(remaining)" -gt 0 ] && before_deadline; }
before_deadline() {
    d=$(cat "$dir/deadline" 2>/dev/null)
    case "$d" in '' | *[!0-9]*) return 1 ;; esac
    [ "$(date +%s)" -lt "$d" ]
}
counts() {
    awk -F'\t' '{c[$1]++} END{printf "new=%d todo=%d doing=%d pr=%d done=%d decision=%d blocked=%d total=%d", c["new"],c["todo"],c["doing"],c["pr"],c["done"],c["decision"],c["blocked"],NR}' "$q"
}
remaining() { # 済みでない行 + 開始時より減った行数
    t=$(cat "$dir/total" 2>/dev/null)
    awk -F'\t' -v t="${t:-0}" -v done="$DONE" '$1 !~ "^(" done ")$"{o++} END{l=t-NR; print (o + (l>0 ? l : 0))}' "$q"
}
next_item() { # doing → todo → それ以外の残り (new)
    awk -F'\t' -v done="$DONE" '$1=="doing"&&d==""{d=$0} $1=="todo"&&t==""{t=$0} $1!~"^(" done "|doing|todo)$"&&n==""{n=$0} END{print (d!="" ? d : (t!="" ? t : n))}' "$q"
}
brief() {
    cat <<EOF
留守番の実行中。残りの作業を決めるのはこのキューで、要約の「次にやること」や記憶ではない。
キュー: $q
件数: $(counts) (残り $(remaining))
次の 1 件: $(next_item)
進め方: doing は続きから、todo は実装して PR、new は読んで振り分ける。状態を変えるのは $me だけ。
  $me set <id> <todo|doing|pr|done|blocked> "<メモ: PR の URL・理由>"
  $me ask <id> <<<'質問の本文'   人の判断が要るとき (decision になる)。AskUserQuestion は使わず次の項目へ
  外部待ちで進めないものは blocked と理由。バックグラウンドの結果待ちは、待たずに別の項目。
報告を書くのは残りが 0 になってから。ユーザーがこの会話で止めるよう言ったときだけ: $me stop "<その発言>"
EOF
}
block() { jq -n --arg r "$1" '{decision: "block", reason: $r}'; exit 0; }

set_one() { # <id> <状態> <メモ>
    case "$2" in
    todo | doing) ;;
    pr | done | decision | blocked) [ -n "$3" ] || die "$2 にはメモが要る (PR の URL・理由・質問): $1" ;;
    *) die "状態が不正: $2 ($1)" ;;
    esac
    note=$(printf '%s' "$3" | head -n 1 | tr '\t' ' ')
    ID="$1" ST="$2" NOTE="$note" awk -F'\t' -v OFS='\t' \
        '$2""==ENVIRON["ID"]""{$1=ENVIRON["ST"]; if(ENVIRON["NOTE"]!="")$4=ENVIRON["NOTE"]; f=1} 1; END{exit !f}' \
        "$q" >"$q.new" || { rm -f "$q.new"; die "キューに無い id: $1"; }
    mv "$q.new" "$q"
    [ "$2" != decision ] || printf '## %s\n\n%s\n\n' "$1" "$3" >>"$dir/questions.md"
}

if [ $# -eq 0 ]; then
    case "$event" in
    Stop)
        active || exit 0
        if running; then
            block "まだ止まらない。$(brief)"
        fi
        c=$(counts)
        [ "$(cat "$dir/reported" 2>/dev/null)" = "$c" ] && exit 0
        printf '%s\n' "$c" >"$dir/reported"
        block "キューの残りが無くなったか、期限を過ぎた。最終報告を 1 回書いて止まる。
件数: $c (残り $(remaining))
報告に書く: 全体の件数と状態ごとの内訳、PR の一覧、blocked の理由、残りがあればその件数。
判断待ちは $dir/questions.md にまとめてある。報告にはこの絶対パスと件数を書き、質問を文末に並べない。
判断待ちが 1 件でもあれば、CLAUDE.md の止まり方に従う (Orca ではカードを needs-decision に移す)。"
        ;;
    SessionStart)
        if running; then brief; fi
        ;;
    PreToolUse) # matcher: AskUserQuestion。留守中に出すと、答えが来るまで全部止まる。
        if running; then
            echo "留守番の実行中なので AskUserQuestion は出さない。質問は $me ask <id> で questions.md にまとめ、次の項目へ進む。ユーザーがこの会話に戻って発言した後なら、$me stop \"<発言>\" で実行を終えてから聞く。" >&2
            exit 2
        fi
        ;;
    UserPromptSubmit)
        if running; then
            echo "留守番の実行がまだ有効 ($(counts))。ユーザーが止めるよう言ったら $me stop \"<発言>\"。言っていなければ、答えた後もキューを続ける。"
        # ponytail: 語の一覧で当てる素朴な判定。外したら /away と打てば始まる。誤って当たっても 1 行の助言だけ。
        elif jq -r '.prompt // ""' <<<"$input" | grep -Eq "止まらず|出かけ|外出|離席|留守|席を外|寝ます|寝る間|while I('| a)m (away|out|asleep)"; then
            echo "ユーザーが席を外す間の作業を頼んでいるなら、作業の前に Skill ツールで away を起動する (違えば無視)。"
        fi
        ;;
    esac
    exit 0
fi

case "$1" in
start) # stdin: id<TAB>題名。既にある id は足さない (状態を保つ)。[時間] は期限、既定 12。
    h=${2:-12}
    case "$h" in '' | *[!0-9]*) die "時間は整数: $h" ;; esac
    mkdir -p "$dir" && touch "$q" || die "作れない: $dir"
    awk -F'\t' -v OFS='\t' -v q="$q" \
        'BEGIN{while((getline l < q)>0){split(l,f,"\t"); seen[f[2]]=1} close(q)} $1!=""&&!seen[$1]++{print "new",$1,$2,""}' >>"$q"
    [ -s "$q" ] || die "項目が 0 件 (stdin に id<TAB>題名 を渡す)"
    wc -l <"$q" | tr -d ' ' >"$dir/total"
    echo $(($(date +%s) + h * 3600)) >"$dir/deadline"
    rm -f "$dir/stopped" "$dir/reported"
    brief
    ;;
set) # set <id> <状態> [メモ] / set - (stdin: id<TAB>状態<TAB>メモ)
    active || die "実行中の留守番は無い"
    if [ "${2:-}" = - ]; then
        bad=0
        while IFS= read -r line || [ -n "$line" ]; do
            [ -n "$line" ] || continue
            id=${line%%$'\t'*}; rest=${line#*$'\t'}
            st=${rest%%$'\t'*}; note=""
            [ "$rest" = "$st" ] || note=${rest#*$'\t'}
            (set_one "$id" "$st" "$note") || bad=1
        done
        [ $bad -eq 0 ] || { counts; echo; die "適用できなかった行がある (上のエラー)。それ以外は適用した"; }
    else
        set_one "${2:?id}" "${3:?状態}" "${4:-}"
    fi
    counts; echo
    ;;
ask) # ask <id> (stdin: 質問の本文。1 行目が要約)
    active || die "実行中の留守番は無い"
    body=$(cat)
    set_one "${2:?id}" decision "$body"
    counts; echo
    ;;
status) active || die "実行中の留守番は無い"; brief ;;
stop) [ -n "${2:-}" ] || die "ユーザーの発言を渡す"; mkdir -p "$dir"; printf '%s\n' "$2" >"$dir/stopped" ;;
*) die "使い方: start [時間] | set <id> <状態> [メモ] | set - | ask <id> | status | stop <発言>" ;;
esac
