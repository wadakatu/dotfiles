#!/bin/bash
# 放置された Claude / Codex のセッションを見つけて知らせ、Orca の端末に /exit を送って終わらせる。KILL はしない。
# 止めるのは、ユーザーが stop を打ったときと、規則 session_autostop が on の巡回だけ。設計は docs/agent-gc-design.md。
#   agent-gc.sh scan --auto       launchd が 10 分ごとに origin/main の写しで回す。新しい候補があれば通知し、
#                                 RULE_session_autostop が list なら止める予定を台帳に書き、on なら stop と同じ手順で止める
#   agent-gc scan                 --auto が無ければ、規則が list でも on でも would stop を出すだけ
#   agent-gc list                 候補と残した理由を一覧にし、listed.tsv に書く
#   agent-gc stop <pid>...        判定し直し、入力欄が空なら /exit を送る (DRY_RUN=1 で表示だけ)
#   agent-gc stop --listed        最後に list で見せた候補を止める
#   agent-gc.sh judge             stdin の JSON 行に reason を足す (テスト用、macOS のコマンドを呼ばない)
#   agent-gc.sh prompt-empty <a>  stdin の端末の末尾で、入力欄が空なら 0 を返す (テスト用)
set -u
export LC_ALL=C

IDLE_H=${IDLE_H:-24}           # この時間 idle なら候補
IDLE_WARN_H=${IDLE_WARN_H:-12} # memory pressure が WARN 以上のときの閾値
# pr-dispatch が起動した指示のまま終わったセッションの閾値 (分)。人は見ていないので、終わったらすぐ止めてメモリを空ける。
# 人が続きを打てば Orca の prompt (最後の指示) から起動の印が消えて、普通の閾値に戻る。
AUTO_IDLE_MIN=${AUTO_IDLE_MIN:-10}
DECISION_IDLE_H=${DECISION_IDLE_H:-168} # Needs decision のカードは、この時間 idle になるまで候補にしない
EXCLUDE_RE=${EXCLUDE_RE:-}     # 候補にしないパスの正規表現 (「触らない」リストとどちらかに当たれば候補にしない)
# 状態の根は cleanup-ledger.sh と同じ STATE_ROOT。テストはこの 1 つを一時ディレクトリに向ける。
STATE_DIR=${STATE_DIR:-"${STATE_ROOT:-$HOME/Library/Application Support}/agent-gc"}
LOG=${LOG:-"$HOME/Library/Logs/agent-gc.log"}
CLAUDE_SESSIONS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions"
CLAUDE_PROJECTS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"

# 止めたものの台帳と「触らない」リストは、掃除ジョブの共有ファイル cleanup-ledger.sh から読む。
# ~/.local/bin/agent-gc は nix の store を挟んだ symlink の連なりでこのファイルを指すので、BASH_SOURCE の
# dirname では home/scripts に届かない。readlink -f は古い macOS に無いので 1 段ずつ辿る (相対のリンクは
# リンクの在る場所から)。回数の上限は、輪になったリンクで回り続けないため。
self=${BASH_SOURCE[0]}
for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -L "$self" ] || break
    link=$(readlink "$self")
    case $link in
        /*) self=$link ;;
        *) self=$(dirname "$self")/$link ;;
    esac
done
# 読めなくても scan と list は今どおり動かす (止めないので要らない)。stop は入口で 1 本も止めずに終わる。
# 「触らない」リストの行が cwd の中を指すとき (祖先の一致) は守らない。worktree-gc は対象を消すと中身も消えるので
# 守るが、セッションを止めても中身は消えない。当てると ~/www の下に 1 行あるだけで ~ や ~/www のセッションが止まらなくなる。
ledger_ok=0
# shellcheck source=home/scripts/cleanup-ledger.sh
if [ -r "$(dirname "$self")/cleanup-ledger.sh" ] && . "$(dirname "$self")/cleanup-ledger.sh"; then ledger_ok=1 keep_ancestors=0; fi

# ログに書き、端末から打ったときは画面にも出す。
log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') $*"
    echo "$line" >>"$LOG"
    [ -t 1 ] && echo "$line"
    return 0
}

notify() {
    osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "agent-gc"' -e 'end run' "$*" >/dev/null 2>&1 || true
}

# 3.2 の表。値が欠けたら、どの段でも keep に倒れる。
judge() {
    jq -c --argjson idle_h "$IDLE_H" --argjson warn_h "$IDLE_WARN_H" --argjson dec_h "$DECISION_IDLE_H" --argjson auto_min "$AUTO_IDLE_MIN" --arg exclude "$EXCLUDE_RE" '
        (if .orca.auto == true then $auto_min / 60 elif (.pressure // 0) >= 2 then $warn_h else $idle_h end) as $th
        | [.orca.sub_states[]? | select(. != "done" and . != "idle")] as $sub
        | .threshold_h = (if .orca.workspace_status == "needs-decision" then [$th, $dec_h] | max else $th end)
        | .reason = (
            if .readable != true then "unreadable"
            elif .status != "idle" then "status=\(.status)"
            elif (.idle_sec | type) != "number" or .idle_sec < $th * 3600 then "idle \((.idle_sec // 0) / 3600 | floor)h"
            elif .orca.ok != true then "orca-unreachable"
            elif .orca.found != true then "not-in-orca"
            elif .orca.state != "done" then "orca \(.orca.state)"
            elif ($sub | length) > 0 then "orca-sub \($sub[0])"
            elif (.orca.workspace_status | type) != "string" then "orca-incomplete"
            elif .orca.workspace_status == "needs-decision" and .idle_sec < $dec_h * 3600 then "needs-decision"
            elif .bg_shell == true then "bg-shell"
            elif .bg_shell != false then "bg-unknown"
            elif $exclude != "" and ((.path // "") | test($exclude)) then "excluded"
            else null end)'
}

# 端末の末尾 (1 行 1 要素の文字列) から、入力欄が空かを見る。書きかけに /exit を足して送らないため。
prompt_empty() {
    local agent=$1 line
    case $agent in
        # 最後の ❯ の行が ❯ だけで、次の行が入力欄の下の罫線であること。複数行の書きかけは 2 行目以降に出る。
        claude) awk '/^❯/ { p = $0; n = ""; getline n; last = p "\n" n } END { exit !(last ~ /^❯[[:space:]]*\n─/) }' ;;
        # 空の入力欄には placeholder が出る。書きかけと文字では見分けられないので、この文言だけを空とみなす。
        codex) line=$(grep '^› ' | tail -1) && [ "$(printf '%s' "$line" | sed 's/[[:space:]]*$//')" = "› Ask Codex to do anything" ] ;;
        *) return 1 ;;
    esac
}

# ps eww の出力から環境変数を 1 つ取り出す。引数にも同じ文字列が出るので、前が空白のものの最後を使う。
env_of() { grep -oE " $2=[^ ]*" <<<"$1" | tail -1 | sed "s/^ $2=//"; }

lstart_of() { TZ=UTC ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//; s/  */ /g'; }

# Codex の rollout から状態を出す: "idle <最後の task_complete の秒>" / "busy" / 空 (読めない)
codex_state() {
    local pid=$1 f last max=0 n=0 ts
    while IFS= read -r f; do
        [ -f "$f" ] || return 0
        # 書きかけの行があれば、今も書いている
        [ "$(tail -c1 "$f" | od -An -c | tr -d ' ')" = '\n' ] || { echo busy; return 0; }
        last=$(tail -n 200 "$f" | jq -r -R 'fromjson? | select(.type == "event_msg") | "\(.payload.type)\t\(.timestamp)"' | tail -1)
        [ -n "$last" ] || return 0
        [ "${last%%$'\t'*}" = task_complete ] || { echo busy; return 0; }
        ts=$(jq -rn --arg t "${last#*$'\t'}" '$t | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601') || return 0
        [ "$ts" -gt "$max" ] && max=$ts
        n=$((n + 1))
    done < <(lsof -p "$pid" -Fn 2>/dev/null | sed -n 's/^n//p' | grep '/\.codex/sessions/.*/rollout-.*\.jsonl$')
    [ "$n" -gt 0 ] && echo "idle $max"
}

# 1 セッション 1 行の JSON を出す。pid を渡せばその 1 本だけ。macOS 専用。
collect() {
    local only=${1:-}
    local now pressure orca_json orca_ok pid comm bg envs lstart pane term wt f readable status ts path key st sid
    now=$(date +%s)
    pressure=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo 0)
    orca_ok=false
    # orca の一覧 (worktree ps・terminal list) は、--limit が無いと 200 件で切れる。
    if orca_json=$(orca worktree ps --limit 1000 --json 2>/dev/null) &&
        jq -e '.result.truncated == false and ((.result.hostScope.omittedHostIds // []) | length) == 0' <<<"$orca_json" >/dev/null 2>&1; then
        orca_ok=true
    else
        orca_json='{}'
    fi

    # プロセスの一覧は 1 回だけ取り、セッションごとに子孫を辿る。子孫にシェルが居れば、ターンを終えた後も
    # 裏のコマンドが走っている (止めると resume で戻らない)。コマンド名は空白を含みうるので 3 列目から行末まで取り、
    # 先頭の - (ログインシェル) とディレクトリを落として比べる (zsh・bash・sh・fish・dash・ksh)。タブのシェルは祖先なので数えない。
    # ponytail: MCP のサーバをシェルのスクリプトで包んで起動している環境では、全部のセッションが bg-shell で残る
    # (agent-gc list の「残すもの」に出る)。そうなったら、除く名前を設定で渡す。
    ps -axo pid=,ppid=,comm= | awk -v only="$only" '
        match($0, /^ *[0-9]+ +[0-9]+ /) {
            split(substr($0, 1, RLENGTH), f, " ")
            comm = substr($0, RLENGTH + 1)
            n++; P[n] = f[1]; C[n] = comm; kids[f[2]] = kids[f[2]] " " f[1]
            name = comm; sub(/^-/, "", name); sub(/.*\//, "", name)
            if (name == "zsh" || name == "bash" || name == "sh" || name == "fish" || name == "dash" || name == "ksh") shell[f[1]] = 1
        }
        END {
            for (i = 1; i <= n; i++) {
                if ((C[i] != "claude" && C[i] != "codex") || (only != "" && P[i] != only)) continue
                bg = "false"; q = P[i]; split("", seen); seen[P[i]] = 1
                while (q != "" && bg == "false") {
                    m = split(q, cur, " "); q = ""
                    for (j = 1; j <= m; j++) {
                        k = split(kids[cur[j]], ch, " ")
                        for (l = 1; l <= k; l++) {
                            if (ch[l] in seen) continue
                            seen[ch[l]] = 1; q = q " " ch[l]
                            if (ch[l] in shell) bg = "true"
                        }
                    }
                }
                print P[i], C[i], bg
            }
        }' | while read -r pid comm bg; do
        envs=$(ps eww -o command= -p "$pid" 2>/dev/null) || continue
        lstart=$(lstart_of "$pid")
        pane=$(env_of "$envs" ORCA_PANE_KEY)
        term=$(env_of "$envs" ORCA_TERMINAL_HANDLE)
        wt=$(env_of "$envs" ORCA_WORKTREE_ID)
        readable=false status="" ts="" path="" sid=""
        if [ "$comm" = claude ]; then
            f="$CLAUDE_SESSIONS/$pid.json"
            if [ -f "$f" ]; then
                # claude -p などは対象外
                # 読めて非対話と分かったものだけ外す。読めないものは unreadable として残し、形式の警告に数える。
                jq -e '(.kind | type) == "string" and .kind != "interactive"' "$f" >/dev/null 2>&1 && continue
                if jq -e --argjson pid "$pid" --arg ls "$lstart" '
                    .pid == $pid and (.procStart | gsub(" +"; " ")) == $ls and (.status | type) == "string"
                    and ((.statusUpdatedAt // .updatedAt) | type) == "number"' "$f" >/dev/null 2>&1; then
                    readable=true
                    status=$(jq -r .status "$f")
                    ts=$(jq -r '(.statusUpdatedAt // .updatedAt) / 1000 | floor' "$f")
                    path=$(jq -r '.cwd // ""' "$f")
                    # 再開の ID。この記録は終了で消えるので、/exit を送る前のここで控える (stop は判定し直すたびにここを通る)。
                    sid=$(jq -r '.sessionId // "" | strings' "$f")
                fi
            fi
        else
            st=$(codex_state "$pid")
            case $st in
                idle\ *) readable=true status=idle ts=${st#idle } ;;
                busy) readable=true status=busy ts=$now ;;
            esac
            path=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')
        fi
        key="$pid:${lstart// /_}:$ts"
        # Orca の一覧は標準入力で渡す。1 MB 近くあり、引数で渡すと macOS の上限を超えて jq が起動しなくなる。
        jq -c --argjson pid "$pid" --arg agent "$comm" --arg lstart "$lstart" --arg key "$key" \
            --argjson readable "$readable" --arg status "$status" --arg ts "$ts" --argjson now "$now" \
            --argjson pressure "$pressure" --arg path "$path" --arg term "$term" --arg wt "$wt" \
            --arg pane "$pane" --argjson orca_ok "$orca_ok" --arg sid "$sid" --arg bg "$bg" '
            . as $o | ([$o.result.worktrees[]? as $w | $w.agents[]? | select($pane != "" and .paneKey == $pane)
              | {state, workspace_status: $w.workspaceStatus,
                 # pr-dispatch が起動した指示のまま、質問でない発言で終わったか。Orca の prompt は最後の指示を、改行を詰めて
                 # 先頭 200 文字に切ったもの (実測)。pr-dispatch.sh の指示は "/<skill> <PR の URL か issue の番号と承認時刻>" の後に "(<launch_mark>…" が続く。
                 # 人が続きを打てば prompt が変わって外れる。最後の発言が質問なら pr-dispatch が「要確認」を付けて人を待つ
                 # (looks_like_question と同じ、最終行が疑問符で終わる)。発言が取れない、または Orca が切り詰める長さ
                 # (8,000 UTF-16) に近く末尾が分からないときも外す (普通の閾値で扱う)。
                 auto: (((.prompt // "") | test("^(/(sync-pr|fix-ci|review-pr-comments) https://github\\.com/[^ ]+/pull/[0-9]+|/issue-worker [0-9]+ --approved-at [^ ]+)\\s+\\(pr-dispatch による自動起動 [0-9]+。"))
                        and ((.lastAssistantMessage // "") | [explode[] | if . > 65535 then 2 else 1 end] | add // 0 | . < 7000)
                        and ([(.lastAssistantMessage // "") | splits("\n") | select(test("\\S"))] | last
                             | . != null and (test("[?？][[:space:]）)」』*]*$") | not)))}] | first) as $a
            | {pid: $pid, agent: $agent, lstart: $lstart, key: $key, readable: $readable, sid: $sid,
               status: $status, idle_sec: (if $ts == "" then null else $now - ($ts | tonumber) end),
               pressure: $pressure, path: $path, term: $term, worktree: $wt,
               bg_shell: (if $bg == "true" then true elif $bg == "false" then false else null end),
               orca: {ok: $orca_ok, found: ($a != null), state: $a.state, workspace_status: $a.workspace_status,
                      auto: $a.auto,
                      sub_states: [$o.result.worktrees[]?.agents[]? | select($pane != "" and .parentPaneKey == $pane) | .state]}}' <<<"$orca_json"
    done
}

# judge の後ろの 1 段。候補の Claude のうち、会話記録に予約を作る呼び出し (CronCreate・ScheduleWakeup の tool_use) か
# /clear で引き継いだ予約 (中身の在る session_cron_carry) が在るものを scheduled、会話記録が引けないものを
# sched-unknown にする (どちらも keep)。未発火の予約は記録の status に出ず、止めると自分で間隔を決める /loop は戻らない。
# jq だけの judge に置かないのは、ファイルを読むため。名前は道具の一覧や本文にも出るので、文字列の一致では決めない。
# 数十 MB になるので grep で行を絞り、当たった行を jq で tool_use・carry の要素か確かめる。当たった行が JSON として
# 読めない、carry の形が読めなければ、分からないとして残す。
# ponytail: 済んだ予約・消した予約でも残る。未発火だけを見分けるなら、CronDelete と発火を突き合わせる。
sched() {
    local row sid f got ok err
    while IFS= read -r row; do
        # 「確かめなくてよい」と「jq が動かなかった」を分けるため、終了コードでなく出力の文字で見る。
        # sched-unknown を付ける jq も失敗したら行が消える (候補にならない。stop では not running で送らない)。
        case $(jq -r 'if .agent == "claude" and .reason == null then "check" else "pass" end' <<<"$row" 2>/dev/null) in
            pass) printf '%s\n' "$row"; continue ;;
            check) ;;
            *) jq -c '.reason = "sched-unknown"' <<<"$row"; continue ;;
        esac
        sid=$(jq -r '.sid // ""' <<<"$row")
        got="" ok=0 err=0
        # ID は glob に入れるので、ID の形でないもの (空も) は引かない。
        case $sid in
            '' | *[!A-Za-z0-9_-]*) ;;
            *)
                # 退避された写し (<ID>.* の別名) も読む。
                for f in "$CLAUDE_PROJECTS"/*/"$sid".*; do
                    [ -f "$f" ] || continue
                    # "<0 予約なし / 1 読めない行 / 2 予約あり> <grep の終了コード> <jq の終了コード>"。grep は 1 が当たらない、2 が読めない。
                    # -a: NUL を含む会話記録でも行を出す (GNU grep は行の代わりに binary file matches を出す)。
                    got=$(grep -a -h -F -e CronCreate -e ScheduleWakeup -e session_cron_carry -- "$f" 2>/dev/null |
                        jq -njR 'reduce (inputs | try (fromjson
                                | if any(.. | objects; (.type == "tool_use" and (.name == "CronCreate" or .name == "ScheduleWakeup"))
                                        or (.type == "session_cron_carry"
                                            and if (.tasks | type == "array") and (.otherArmed | type == "array" or type == "null")
                                                then (.tasks | length) + (.otherArmed | length) > 0 or .wakeup != null
                                                else error end))
                                  then 2 else 0 end) catch 1) as $s (0; if $s > . then $s else . end)' 2>/dev/null
                        printf ' %s %s' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}")
                    case $got in
                        "2 "[01]" 0") got=scheduled; break ;;
                        "0 "[01]" 0") ok=1 ;;
                        *) err=1 ;;
                    esac
                done
                ;;
        esac
        if [ "$got" = scheduled ]; then
            jq -c '.reason = "scheduled"' <<<"$row"
        elif [ "$ok" = 1 ] && [ "$err" = 0 ]; then
            printf '%s\n' "$row"
        else
            jq -c '.reason = "sched-unknown"' <<<"$row"
        fi
    done
}

# 規則 session_autostop の値 (off / list / on)。設定ファイル (worktree-gc と共有) は別の bash で source し、規則の値だけを
# 持ち出す (DRY_RUN や REPO を持ち込まない)。ファイルが在るときはファイルの値だけを使い (環境変数は source の前に消す。
# 行を消したのに環境に残った on で動かないように)、ファイルが無ければ環境変数を読む。worktree-gc と同じ set -euo pipefail で読み、
# 途中で失敗する設定 (構文エラー・失敗する行・未設定の変数・最後が偽で終わる行) は off にする (bash の source は失敗した行の
# 後も、その前の行を読み込んだまま続く。worktree-gc が止まる設定で、こちらだけ on で動かないように)。共有ファイルを読めない回も off。
# パスに何か在れば、環境変数に戻らない。通常ファイル (リンク先も含む) だけを読み、読めなければ off。リンク先の無い symlink・
# ディレクトリ・FIFO などは読まずに off (FIFO を source すると書き手を待ち続け、巡回が止まる)。
# 「触らない」リストの場所 (CLEANUP_KEEP) も持ち帰る。worktree-gc は設定ファイルを読んでから共有ファイルを読むので、
# 子でも同じ順で両方を source し (共有ファイルは代入と関数の定義だけ)、worktree-gc が使うパスを決めさせる (既定の場所を
# ここに書き写さない)。こちらが別のリストを読んでいるなら、守るものが食い違うので off にする (リストは合わせにいかない。
# 手で打つ stop は今のまま)。値はタブで区切って持ち帰る。
autostop_mode() {
    local cfg=${WORKTREE_GC_CONFIG:-$HOME/.config/worktree-gc.env} RULE_session_autostop=${RULE_session_autostop-} out keep
    [ "$ledger_ok" = 1 ] || { echo off; return 0; }
    if [ -e "$cfg" ] || [ -L "$cfg" ]; then
        if [ ! -f "$cfg" ] || ! out=$("$BASH" -euo pipefail -c 'unset RULE_session_autostop; . "$1" >/dev/null 2>&1; . "$2"
            printf "%s\t%s" "${RULE_session_autostop-}" "$CLEANUP_KEEP"' _ "$cfg" "$(dirname "$self")/cleanup-ledger.sh" 2>/dev/null); then
            log "WARN: $cfg を読めない。session_autostop は off として扱う"
            echo off
            return 0
        fi
        RULE_session_autostop=${out%%$'\t'*} keep=${out#*$'\t'}
        if [ "$keep" != "$CLEANUP_KEEP" ]; then
            log "WARN: $cfg の CLEANUP_KEEP=$keep が agent-gc の「触らない」リスト $CLEANUP_KEEP と違う。session_autostop は off として扱う"
            echo off
            return 0
        fi
    fi
    rule_mode session_autostop
}

scan() {
    local rows cands n new seen alive mode auto=0 stopped=0 unconfirmed=0 ledger_failed=0 quiet=0 k m
    mkdir -p "$STATE_DIR"
    touch "$STATE_DIR/notified.tsv"
    mode=$(autostop_mode)
    # 送る・台帳に書くのは、LaunchAgent の巡回 (--auto) だけ。手で打つ scan と DRY_RUN=1 は would stop で止まる。
    [ "${1:-}" = --auto ] && [ "${DRY_RUN:-0}" != 1 ] && auto=1
    # on の巡回は自分で止めるので、候補の通知の代わりに、止めた本数の通知を出す (下)。
    [ "$mode" = on ] && [ "$auto" = 1 ] && quiet=1
    rows=$(collect | judge | sched)
    cands=$(jq -r 'select(.reason == null) | .key' <<<"$rows")
    n=$(grep -c . <<<"$cands")
    new=$(grep -vxF -f "$STATE_DIR/notified.tsv" <<<"$cands" | grep -c .)
    # 鍵はプロセスが終わるまで残す。一時的に候補から外れても、同じ放置を 2 回知らせない。
    # 通知を出さない回 (on の巡回) は新しい鍵を足さない。止めなかった候補を、規則を戻した後に知らせるため。
    alive=$(jq -r '.key | split(":")[:2] | join(":")' <<<"$rows")
    seen=$({ cat "$STATE_DIR/notified.tsv"; [ "$quiet" = 1 ] || printf '%s\n' "$cands"; } | grep . | sort -u |
        while IFS= read -r k; do grep -qxF "$(cut -d: -f1-2 <<<"$k")" <<<"$alive" && echo "$k"; done)
    printf '%s\n' "$seen" | grep . >"$STATE_DIR/notified.tsv"
    if [ "$new" -gt 0 ] && [ "$quiet" = 0 ]; then
        notify "止める候補 $n 本（新規 $new）。agent-gc list で確かめて agent-gc stop --listed"
    fi

    # 記録の形式が変わって 1 本も読めなくなったら、その日 1 回だけ知らせる
    if jq -e -s 'map(select(.agent == "claude")) | length > 0 and all(.readable == false)' <<<"$rows" >/dev/null &&
        [ "$(cat "$STATE_DIR/format-warned" 2>/dev/null)" != "$(date +%F)" ]; then
        log "WARN: claude のプロセスはあるが ~/.claude/sessions を 1 本も読めない"
        notify "~/.claude/sessions を読めません。形式が変わった可能性があります"
        date +%F >"$STATE_DIR/format-warned"
    fi
    log "scan pressure=$(jq -rs '.[0].pressure // "-"' <<<"$rows") sessions=$(grep -c . <<<"$rows")" \
        "candidates=$n new=$new unreadable=$(jq -s 'map(select(.reason == "unreadable")) | length' <<<"$rows")" \
        "sched_unknown=$(jq -s 'map(select(.reason == "sched-unknown")) | length' <<<"$rows")"

    # 止める処理に進むのは list と on だけ (空や想定外の値で、stop_each の手で打つ経路に落ちないように)。
    case $mode in list | on) ;; *) return 0 ;; esac
    cands=$(jq -r 'select(.reason == null) | "\(.pid)\t\(.key)"' <<<"$rows")
    [ -n "$cands" ] || return 0
    # 手で打つ scan と DRY_RUN=1 は、stop の DRY_RUN と同じ所 (would stop) で止まる。
    [ "$auto" = 1 ] || local DRY_RUN=1
    stop_each "$mode" "$cands"
    if [ "$auto" = 1 ] && [ "$mode" = on ] && [ $((stopped + unconfirmed)) -gt 0 ]; then
        m=""
        [ "$unconfirmed" = 0 ] || m="。終了を確認できない $unconfirmed 本"
        if [ "$ledger_failed" = 1 ]; then m="$m。台帳に書けなかった。戻し方はログ $LOG"; else m="$m。戻し方は cleanup-ledger"; fi
        notify "放置セッション $stopped 本を止めた$m"
    fi
}

list() {
    local rows
    mkdir -p "$STATE_DIR"
    rows=$(collect | judge | sched)
    jq -r 'select(.reason == null) | "\(.pid)\t\(.key)"' <<<"$rows" >"$STATE_DIR/listed.tsv"
    jq -rs '
        def h: if .idle_sec == null then "-" else "\(.idle_sec / 3600 | floor)h" end;
        (map(select(.reason == null)) | sort_by(-.idle_sec)) as $c
        | "候補 \($c | length) 本 (agent-gc stop --listed で止める)",
          ($c[] | "  \(.pid)\t\(.agent)\t\(h)\t\(.path)"),
          "", "残すもの",
          (map(select(.reason != null)) | sort_by(.reason)[] | "  \(.pid)\t\(.agent)\t\(h)\t\(.reason)\t\(.path)")
    ' <<<"$rows"
}

# 起動時のコマンドライン (ps の 1 行) から、再開に付けてよい引数 (--plugin-dir・--model・--effort) だけを
# printf %q で引用して出す。位置引数の指示 (/some-command <URL>) や --prefill を付けると、再開したときに
# 次のターンとして実行されるので、起動時の引数をそのまま付けない。
# ps は argv の境界を残さない (空白で繋いだ 1 行) ので、空白で割ってから値を組み直す。
#   --plugin-dir: 値に空白が入りうる (~/Library/Application Support/...)。続くトークンを足していき、
#                 実在するディレクトリになる最長のものを値にする。どれも当たらなければ付けない。
#   --model・--effort: 値は 1 トークン。--flag=値 の形も読む。
#   --model・--effort の値が空か - で始まるときは、値が欠けているので flag ごと付けない。
#   --resume・-r: 値 (ID) ごと読み飛ばす。台帳の戻し方で再開したセッションを次に止めるとき、ID を位置引数と
#                 みなして止まると、許可した引数が落ちる。次のトークンが - で始まるときは値とみなさない。
# 走査は、許可した flag の値でも - で始まるのでもない最初のトークン (位置引数の始まり) で止める。指示の本文に
# --model などが書かれていても拾わないため。
# ponytail: 位置引数や、値を取るほかの flag (--agent <名前> など) より後ろの許可 flag は取りこぼす
# (取りこぼしても再開時の設定が既定に戻るだけ)。正確にするなら sysctl KERN_PROCARGS2 で argv の境界を取る。
resume_args() {
    local w out="" i=1 n f k acc best bestk
    # 本文の * や ? をカレントのファイル名に展開しないよう、割る間だけ glob を止める。
    set -f
    read -ra w <<<"$1"
    set +f
    n=${#w[@]}
    while [ "$i" -lt "$n" ]; do # w[0] はプログラム名
        f=${w[$i]}
        case $f in
            --plugin-dir | --plugin-dir=*)
                best="" bestk=$i acc=""
                [ "$f" = --plugin-dir ] || { acc=${f#--plugin-dir=}; [ -d "$acc" ] && best=$acc; }
                k=$((i + 1))
                while [ "$k" -lt "$n" ]; do
                    case ${w[$k]} in --*) break ;; esac
                    acc=${acc:+$acc }${w[$k]}
                    if [ -d "$acc" ]; then best=$acc bestk=$k; fi
                    k=$((k + 1))
                done
                [ -z "$best" ] || out="$out --plugin-dir $(printf %q "$best")"
                i=$((bestk + 1))
                ;;
            --model | --effort)
                i=$((i + 1))
                if [ "$i" -lt "$n" ]; then
                    case ${w[$i]} in
                        -*) ;;
                        *) out="$out $f $(printf %q "${w[$i]}")"; i=$((i + 1)) ;;
                    esac
                fi
                ;;
            --model=* | --effort=*)
                case ${f#*=} in
                    '' | -*) ;;
                    *) out="$out ${f%%=*} $(printf %q "${f#*=}")" ;;
                esac
                i=$((i + 1))
                ;;
            --resume | -r)
                i=$((i + 1))
                if [ "$i" -lt "$n" ]; then case ${w[$i]} in -*) ;; *) i=$((i + 1)) ;; esac; fi
                ;;
            -*) i=$((i + 1)) ;;
            *) break ;;
        esac
    done
    printf '%s' "$out"
}

stop() {
    local targets stopped=0 unconfirmed=0 ledger_failed=0
    if [ "${1:-}" = --listed ]; then
        targets=$(cat "$STATE_DIR/listed.tsv" 2>/dev/null)
        [ -n "$targets" ] || { echo "listed.tsv が空です。先に agent-gc list を打ってください" >&2; return 1; }
    else
        [ $# -gt 0 ] || { echo "usage: agent-gc stop <pid>... | --listed" >&2; return 1; }
        targets=$(printf '%s\t\n' "$@")
    fi
    stop_each manual "$targets"
}

# stop の本体。手で打つ stop (manual) と、scan の巡回 (規則 session_autostop の list / on) が同じ手順を通る。
# <行> は 1 行 1 本の「pid<TAB>鍵」(鍵が空なら照合しない)。違うのは送る所だけ:
#   manual: 送る。台帳に書けなくても次の 1 本へ進む。
#   list:   送らずに、止める予定を台帳に書く (ledger_plan)。
#   on:     始めに台帳に追記できるかを確かめ、自分が送ったプロセス (autostop-sent.tsv) には 2 度送らない。
#           止めた後に台帳に書けなければ、戻し方をログに書いて、その回の残りは止めない。
# 止めた本数は呼び側の stopped と unconfirmed (終了を確認できない) に足し、台帳に書けなかった回は ledger_failed を 1 にする。
# 控えは pid:開始時刻 の追記だけで、間引かない (間引く回に読み損ねると印が消え、同じプロセスへ送り直す入口になる)。
# pid が使い回されても開始時刻が違うので当たらない。
# ponytail: 控えは止めた 1 本につき 1 行増える (年に数千行)。大きくなったら、生きているプロセスの分だけ残す。
stop_each() { # stop_each <manual|list|on> <行>
    local mode=$1 targets=$2 row pid want reason term agent terms path sid restore lost key rule warned msg send_err
    local sent_log="$STATE_DIR/autostop-sent.tsv"
    case $mode in manual | list | on) ;; *) log "WARN: stop_each の mode '$mode' は使えない。1 本も止めない"; return 1 ;; esac
    # 共有ファイルが無ければ、何を守るかも、止めたものをどこに残すかも分からないので 1 本も止めない。
    if [ "$ledger_ok" != 1 ]; then
        log "WARN: $(dirname "$self")/cleanup-ledger.sh を読めない。1 本も止めない"
        return 1
    fi
    # 「触らない」リストは 1 回だけ読む (途中でファイルが変わっても、この回の判定は変えない)。無い・読めない回は、
    # 何を守るべきか分からないので 1 本も /exit を送らない (worktree-gc と同じ。守るものが無いことは空のファイルで表す)。
    # 通知はその日 1 回だけ。印は worktree-gc のものと分ける (片方の通知で、もう片方の知らせを消さないため)。
    # 手で流す DRY_RUN では通知も印も出さない (worktree-gc と同じ。その日の本番の通知を消さないため)。
    # 「無い」と「読めない行が在る」は印を分ける (同じ日に、無い → 作った → 書き間違い、でも 2 本目が出るように)。
    if ! keep_load; then
        if [ "$keep_error" = bad ]; then
            log "WARN: 「触らない」リスト $CLEANUP_KEEP に読めない行がある。1 本も止めない"
            warned="$STATE_DIR/keep-unreadable-warned"
            msg="「触らない」リスト $CLEANUP_KEEP に読めない行があるので stop を止めています (行番号はログに)"
        else
            log "WARN: 「触らない」リスト $CLEANUP_KEEP が無いか読めない。1 本も止めない (守るものが無ければ空のファイルを置く)"
            warned="$STATE_DIR/keep-missing-warned"
            msg="「触らない」リスト $CLEANUP_KEEP が無いので stop を止めています。守るものが無ければ空のファイルを置く"
        fi
        if [ "${DRY_RUN:-0}" != 1 ] && [ "$(cat "$warned" 2>/dev/null)" != "$(date +%F)" ]; then
            notify "$msg"
            { mkdir -p "$STATE_DIR" && date +%F >"$warned"; } 2>/dev/null || log "WARN: 通知済みの印を書けない $warned"
        fi
        return 1
    fi
    # on の巡回は、止めた後に台帳へ書けないと戻し方が残らないので、送る前に追記できることを確かめる。
    # 書けない回は 1 本も止めず、通知はその日 1 回だけ。
    if [ "$mode" = on ] && [ "${DRY_RUN:-0}" != 1 ] && ! { mkdir -p "${CLEANUP_LEDGER%/*}" && : >>"$CLEANUP_LEDGER"; } 2>/dev/null; then
        log "WARN: 台帳に書けない $CLEANUP_LEDGER。1 本も止めない"
        warned="$STATE_DIR/ledger-unwritable-warned"
        if [ "$(cat "$warned" 2>/dev/null)" != "$(date +%F)" ]; then
            notify "台帳 $CLEANUP_LEDGER に書けないので、放置セッションを止めていません"
            { mkdir -p "$STATE_DIR" && date +%F >"$warned"; } 2>/dev/null || log "WARN: 通知済みの印を書けない $warned"
        fi
        return 1
    fi
    while IFS=$'\t' read -r pid want; do
        [ -n "$pid" ] || continue
        # 前の 1 本の終了待ちの間に再開されることがあるので、送る直前に 1 本ずつ取り直す
        [[ "$pid" =~ ^[0-9]+$ ]] || { log "skip pid=$pid: not a pid"; continue; }
        row=$(collect "$pid" | judge | sched)
        terms=$(orca terminal list --limit 1000 --json 2>/dev/null)
        agent=$(jq -r '.agent // "?"' <<<"$row" 2>/dev/null)
        if [ -z "$row" ]; then log "skip pid=$pid: not running"; continue; fi
        reason=$(jq -r '.reason // empty' <<<"$row")
        if [ -n "$reason" ]; then log "skip $agent pid=$pid: $reason"; continue; fi
        if [ -n "$want" ] && [ "$want" != "$(jq -r .key <<<"$row")" ]; then log "skip $agent pid=$pid: changed since list"; continue; fi
        key=$(jq -r .key <<<"$row")
        # 鍵から状態の時刻 (最後の欄) を落とした pid:開始時刻 が、同じプロセスの印。手で打つ stop は控えを見ない。
        # list も見る (on で送って終わらなかったものは、on に戻しても止めないので、予定にも載せない)。
        if [ "$mode" != manual ] && [ -e "$sent_log" ]; then
            grep -qxF -- "${key%:*}" "$sent_log" 2>/dev/null
            case $? in
                0) log "skip $agent pid=$pid: exit-sent"; continue ;;
                1) ;;
                # 在るのに読めない回は、送ったかが分からないので送らない。
                *) log "skip $agent pid=$pid: 控えを読めない $sent_log"; continue ;;
            esac
        fi
        path=$(jq -r .path <<<"$row")
        # cwd が取れない (記録に cwd が無い、Codex の lsof が失敗した) と、リストに当たるか判定できない。
        # 材料が欠けたら止めない側に倒す (空の cwd は keep_match のどの行にも当たらず、そのまま止まってしまう)。
        case $path in /*) ;; *) log "skip $agent pid=$pid: cwd が分からない"; continue ;; esac
        if keep_match "$path"; then log "skip $agent pid=$pid: 「触らない」リストに当たる $path"; continue; fi
        term=$(jq -r .term <<<"$row")
        # agentIdentity は時々 null で返る (実測)。別のエージェントと出たときだけ止めない。入力欄は画面で確かめる。
        if [ -z "$term" ] || ! jq -e --arg h "$term" --arg a "$agent" \
            'any(.result.terminals[]?; .handle == $h and (.agentIdentity == null or .agentIdentity == $a))' <<<"$terms" >/dev/null 2>&1; then
            log "skip $agent pid=$pid: Orca の端末が見つからない"; continue
        fi
        # 台帳に残す戻し方。起動時の引数はプロセスと一緒に消えるので、/exit を送る前に組む。
        # 送る直前の確認 (下の a・b) の後に外部コマンドを挟まないよう、確認より先に組む。
        # 許可した引数は --resume の前に置く (再開したセッションを次に止めたとき、resume_args が --resume の値を
        # 位置引数と取り違えずに済む。Orca 自身の再開も --resume を最後に置く)。
        # Codex の ID は rollout の 1 行目から引けそうだが、codex resume <ID> で再開まで通るかを確かめていないので
        # 残さず、一覧から選ばせる。
        sid=$(jq -r '.sid // ""' <<<"$row")
        if [ "$agent" = claude ]; then
            restore="cd $(printf %q "$path") && claude$(resume_args "$(ps -ww -o args= -p "$pid" 2>/dev/null)") --resume${sid:+ $(printf %q "$sid")}"
            # resume で戻らないもの (https://code.claude.com/docs/en/scheduled-tasks.md の Limitations)。在ったかは見ていない。
            lost="裏のコマンド・モニター・自分で間隔を決める /loop（在ったかは分からない）"
        else
            restore="cd $(printf %q "$path") && codex resume" sid="" lost=""
        fi
        # 注記は # のコメントにしない。対話の zsh は既定で interactive_comments が無効なので、貼ると # 以降が
        # 引数として渡り、再開のときに次のターンとして実行される。: は引数を読み捨てるだけなので bash でも zsh でも無害。
        [ -n "$sid" ] || restore=": 一覧から選ぶ; $restore"
        rule=$(jq -r 'if .orca.auto == true then "pr-dispatch の自動起動 idle \(.idle_sec / 60 | floor)m >= \(.threshold_h * 60 | round)m"
            else "idle \(.idle_sec / 3600 | floor)h >= \(.threshold_h)h" end' <<<"$row")
        [ "$(jq -r '.pressure // 0' <<<"$row")" -ge 2 ] && rule="$rule (memory pressure WARN)"
        # on の巡回は、送ってから台帳に書くまで最大 20 秒待つ。その間に巡回が止まっても戻し方が残るよう、先にログに書く。
        # log は date を呼ぶので、(a)・(b) の確認より前に置く (確認の後は外部コマンドを挟まずに送る)。
        if [ "$mode" = on ] && [ "${DRY_RUN:-0}" != 1 ]; then log "送る予定 $agent pid=$pid 戻し方 $restore"; fi
        # 判定の後に始まったターンを拾うため、送る直前に (a) 記録の読み直し、(b) 入力欄の順に続けて確かめる。
        # (a) 判定のときと同じく idle で、状態の時刻も判定のときのまま (鍵の最後の欄。lstart にも : が入るので最後を取る)。
        if [ "$agent" = claude ]; then
            jq -e --arg ts "${key##*:}" '.status == "idle" and ((.statusUpdatedAt // .updatedAt) / 1000 | floor | tostring) == $ts' \
                "$CLAUDE_SESSIONS/$pid.json" >/dev/null 2>&1
        else
            [ "$(codex_state "$pid")" = "idle ${key##*:}" ]
        fi || { log "skip $agent pid=$pid: changed before send"; continue; }
        # (b) 既定の read は出力の履歴なので、差分で描いた書きかけを見落とす。今の描画 (--screen) で見る。
        # draft は Orca の入力欄に書きかけの文字。あれば使うつもりなので止めない。
        if ! orca terminal read --terminal "$term" --screen --json 2>/dev/null |
            jq -r '.result.terminal | if .source == "screen" and ((.draft // "") == "") then .tail[] else empty end' |
            prompt_empty "$agent"; then
            log "skip $agent pid=$pid: input not empty"; continue
        fi
        # (b) の後は外部コマンドを挟まずに送る。
        if [ "${DRY_RUN:-0}" = 1 ]; then echo "would stop $agent pid=$pid $path"; continue; fi
        if [ "$mode" = list ]; then
            ledger_plan "$key" session "$agent $path" "$rule" "$restore" "$lost" || log "WARN: 台帳に書けない $CLEANUP_LEDGER"
            log "plan $agent pid=$pid path=$path"
            continue
        fi
        # 控えは送る前に書く (後に書くと、書けない回に 10 分ごとの送り直しが残る)。書けなければ送らない。
        # 送信が失敗したものも控えに残る (その先は手で打つ stop)。追記はシェルの組み込みで、外部コマンドを挟まない。
        if [ "$mode" = on ] && ! { printf '%s\n' "${key%:*}" >>"$sent_log"; } 2>/dev/null; then
            log "skip $agent pid=$pid: 控え $sent_log に書けない"; continue
        fi
        send_err=0
        if ! orca terminal send --terminal "$term" --text /exit --enter --json >/dev/null 2>&1; then
            log "failed $agent pid=$pid: send"
            # 巡回は控えに印を残したので、以後は exit-sent で飛ばす。届いていれば終わるので、終了を待って台帳と通知に載せる。
            # 終わったら届いていたので、止めた行のまま書く。印は終わらなかったときの規則にだけ使う。
            [ "$mode" = on ] || continue
            send_err=1
        fi
        local lstart i
        lstart=$(jq -r .lstart <<<"$row")
        for i in $(seq 20); do
            [ "$(lstart_of "$pid")" = "$lstart" ] || break
            sleep 1
        done
        if [ "$(lstart_of "$pid")" = "$lstart" ]; then
            log "failed $agent pid=$pid: still running after /exit"
            # /exit は届いていて、待ち時間の後で終わることがある。そのとき台帳に無いと戻し方が残らないので、印を付けて書く。
            if [ "$send_err" = 1 ]; then rule="$rule (/exit の送信がエラー・終了は未確認)"; else rule="$rule (/exit 送信済み・終了は未確認)"; fi
            unconfirmed=$((unconfirmed + 1))
        else
            log "stopped $agent pid=$pid idle=$(jq -r '.idle_sec / 3600 | floor' <<<"$row")h path=$path"
            stopped=$((stopped + 1))
        fi
        # 手で打つ stop は、書けなくても次の 1 本は続ける (打った人が画面で見る)。巡回は、戻し方をログに残して残りを止めない。
        if ! ledger_add session "$agent $path" "$rule" "$restore" "$lost"; then
            log "WARN: 台帳に書けない $CLEANUP_LEDGER"
            if [ "$mode" = on ]; then log "WARN: 戻し方 $restore。この回の残りは止めない"; ledger_failed=1; break; fi
        fi
    done <<<"$targets"
}

case "${1:-}" in
    scan) shift; scan "$@" ;;
    list) list ;;
    stop) shift; stop "$@" ;;
    judge) judge ;;
    prompt-empty) prompt_empty "${2:-}" ;;
    *) echo "usage: agent-gc {scan [--auto]|list|stop <pid>...|stop --listed}" >&2; exit 2 ;;
esac
