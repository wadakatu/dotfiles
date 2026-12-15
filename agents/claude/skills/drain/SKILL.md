---
name: drain
description: 留守中に open issue を全件振り分けて、できるものを PR にする。全件を作業キューに入れ、全件に行き先（done・判断待ち・外部待ち・見送り）が付くまで Stop hook が止まらせない。`/drain [gh issue list の絞り込み]` で始め、`/drain status` で状況、`/drain off` で外す。
disable-model-invocation: true
argument-hint: "[off|status|<gh issue list の引数>]"
allowed-tools: Bash(~/.claude/hooks/work-queue.sh *)
---

# /drain

!`~/.claude/hooks/work-queue.sh drain ${CLAUDE_SESSION_ID} $ARGUMENTS`

上が作業キュー（`~/.claude/hooks/work-queue.sh`、セッション `${CLAUDE_SESSION_ID}`）の状態。引数が `off` なら、上の出力を伝えて終わる。`status` なら、上の出力を伝えてから作業を続ける（残りがあるうちは止まれない）。
それ以外は、キューの残り（todo と ready）が 0 になるまで続ける。止まろうとすると Stop hook が差し戻し、残りがあるうちは AskUserQuestion も止められる。

```bash
~/.claude/hooks/work-queue.sh next ${CLAUDE_SESSION_ID} 5                              # 次の候補
~/.claude/hooks/work-queue.sh set ${CLAUDE_SESSION_ID} <id> ready                      # 振り分け: 今できる
~/.claude/hooks/work-queue.sh set ${CLAUDE_SESSION_ID} <id> done "<PR の URL>"         # 終わったら 1 件ごとに
~/.claude/hooks/work-queue.sh set ${CLAUDE_SESSION_ID} <id> decision "<聞きたいこと>"  # 人の判断が要る。聞かずに次へ
~/.claude/hooks/work-queue.sh set ${CLAUDE_SESSION_ID} <id> external "<何を待つか>"    # 外部待ち
~/.claude/hooks/work-queue.sh set ${CLAUDE_SESSION_ID} <id> skip "<理由>"              # 見送り（重複・対応済み・範囲外）
~/.claude/hooks/work-queue.sh status ${CLAUDE_SESSION_ID}
```

## 進め方

1. 振り分けは、読み取りだけのサブエージェントに 30〜50 件ずつ渡し、件ごとに `ready` / `decision` / `external` / `skip` と理由を返させて `set` する。キューの更新は自分で行う。
2. その間に `next` の先頭（ready）から実装する。1 件終えるごとに `set`。PR は普段の流れ（テスト → レビュー → PR）で出す。
3. 人の判断が要るものは聞かずに `decision` にして note に聞きたいことを書き、次へ進む。見た範囲が判断待ちばかりでも、残りが 0 でなければ全体は終わっていない。
4. 残りが 0 になったら、`status` の出力を最終報告に貼り、判断待ちを AskUserQuestion 1 回にまとめて聞く。

委任の線引き（聞かずに進めるもの・止まって聞くもの）はグローバルの CLAUDE.md のまま変えない。止まって聞く側に当たる件は `decision` にする。

キューは 1 セッション 1 リポジトリ（id は issue 番号）。title の後ろに issue の URL がある。

止める: Esc で割り込む、`/drain off`、または `touch ~/"Library/Application Support/work-queue/BRAKE"`（全セッション）。
