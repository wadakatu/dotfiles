---
name: next
description: 現在の PR の状態を確認し、計画中の次のタスクへ進む。マージ済みなら default ブランチを同期して進み、マージ前でも次のタスクがその PR に依存しなければ待たずに始める。「PRをマージしました 次に進んでください」「次に進んでください」の定型フローを1コマンド化。
---

# /next

PR の状態確認 → （マージ済みなら）default ブランチ同期 → 次タスク着手、のキュー進行を行う。
マージを待つのは、次のタスクがマージ前の PR に依存するときだけ。依存していても、auto-merge が掛かっていれば止まらずマージを待つ。

## 処理フロー

1. **現在の PR の状態確認**
    - `git branch --show-current` で現ブランチを確認
    - `gh pr view --json number,state,mergedAt,url,autoMergeRequest` で現ブランチの PR の状態を確認
    - マージ済み → 手順 2 へ
    - open → 手順 2 は飛ばして手順 3 へ（この PR・ブランチ・カードには触らない）
    - マージされずに閉じられている → **ここで停止**し、状況を報告する
    - 現ブランチに PR がない場合（すでに default ブランチ上にいる等）は手順 3 へ進む

2. **default ブランチの同期とローカル掃除**（PR がマージ済みのときだけ）
    - **Orca が管理する worktree にいるとき**（`orca worktree current --json` が `"ok": true` で `isMainWorktree` が false）:
        - switch・pull・ブランチ削除はしない（default ブランチは main checkout で使用中なので worktree では switch できない）
        - `orca worktree set --worktree current --workspace-status completed --comment "#<番号> マージ済み。<結果か残る確認事項>" --json` でボードを Done にする
        - この worktree 自体は消さない（自分のタブごと閉じるため）。worktree-gc が削除条件を確かめて消す
    - それ以外（main checkout や Orca 外）:
        - default ブランチ（`gh repo view --json defaultBranchRef` で確認）へ switch → `git pull --ff-only`
        - マージ済みの作業ブランチを `git branch -d` で削除する（`-D` は使わない。削除できない場合は理由を報告して残す）

3. **次タスクの特定**
    - 次タスクは以下の優先順で特定する:
        1. 会話中で合意済みの計画・タスクリストの次項目
        2. エピック issue / tracking issue のチェックリストの未完了項目
        3. ユーザーの直前の指示
    - すでに誰かが着手している項目は飛ばす。open の PR がある項目（issue なら `gh issue view <N> --json closedByPullRequestsReferences`、それ以外は `gh pr list --state open` の題名とブランチ名）と、worktree が既にある項目（`git worktree list`、Orca なら `orca worktree list --json`）
    - 自動のキュー（pr-dispatch）が扱う issue は選ばない。次のどれかに当たるもの:
        - キューのラベル（`~/Library/Application Support/pr-dispatch/config` の `queue_label`）が付いている（起動待ち）
        - 起動済み（ラベルは起動のときに外れる）: `git worktree list --porcelain` に `issue-<番号>-` で始まる branch がある、
          または `gh issue view <番号> --json closedByPullRequestsReferences` に open の PR がある
    - 候補が複数ある・特定できない場合は、候補を並べてユーザーに確認する（勝手に選ばない）

4. **マージ前の PR に依存するかの判定**（この計画の PR で、まだマージされていないものがあるときだけ）
    - 次のどれかに当たれば「依存する」:
        - マージ前の PR が足した・変えたもの（関数・型・スキーマ・migration・設定・生成物）を、次のタスクが使う
        - マージ前の PR と同じファイルの同じ箇所を触る見込みがある（`gh pr diff <番号> --name-only` と次のタスクの対象を突き合わせる）
        - 計画や issue に順序が書かれている（「〜の後」、issue の `blockedBy`、チェックリストの前提）
    - 依存する、または判定できないが、待っている PR すべてに auto-merge が掛かっている（`autoMergeRequest` が null でない）→ 止まらずにマージを待つ。チェックの完了ではなくマージを待つ（チェックが通っても、必須レビューなどで open のまま残りうる）
        - 数分おきに `gh pr view <番号> --json state,autoMergeRequest` と `gh pr checks <番号>`（失敗があれば exit 1）を見る。Monitor か `until` ループで回し、foreground の sleep で刻まない
        - MERGED になったら手順 3 からやり直す（待つ間に他の人やキューが着手していないか、未マージの依存が残っていないかを見直す）。手順 2 の掃除は、マージされたのが現ブランチの PR のときだけ行い、別の PR なら現在のブランチとカードはそのまま残す
        - 未マージのまま CLOSED になった・`autoMergeRequest` が null に戻った・チェックが落ちた → 下の停止に合流する
        - 現ブランチの PR に conflict（`mergeable` が CONFLICTING）か新しいレビューコメントが付いた → 待つのをやめ、理由を報告して終える。この worktree でエージェントが動いている間は、自動の修正（pr-dispatch など）が起動しない
    - 依存する、または判定できない（auto-merge なし）→ **ここで停止**し、待っている PR の現状（open / CI / レビュー状態）を簡潔に報告する。マージ前の PR のブランチから次のブランチを切って進めることはしない
    - 依存しない → 根拠を 1 行で示して手順 5 へ

5. **着手**
    - **「次: 〜」と簡潔に提示してから**着手する。マージ前の PR を残して進むときは、その URL も 1 行で示す（マージと auto-merge を掛けるのは人）
    - 次のタスクは default ブランチの最新から始める。マージ前の PR のブランチからは切らない
        - Orca では `orca worktree create` で新しい worktree を作り、元の worktree は PR 対応用に残す
            - 同じ計画の続きは、計画をまとめる親を `--parent-worktree` で指定する。直前の作業がその子なら `orca worktree current --json` の `result.worktree.parent.address.worktree` を使う。独立した仕事や親を特定できない場合は `--no-parent` を明示し、今いる worktree が自動で親になるのを防ぐ
            - `--comment "<着手の前提>。次は<最初の作業>"` を作成時に付ける。作成後に `orca worktree show --worktree "id:<作成した worktree の id>" --json` で親とメモを確認する
        - それ以外: `git fetch origin` のあと `git switch -c <新しいブランチ> origin/<default ブランチ>`。未コミットの変更が残っていたら止まって報告する。マージ前の PR のブランチは消さない
    - 以降は通常のフロー（実装 → 検証 → `/pr`）に従う

## 注意事項

- 依存の判定を省略しない。依存するタスクをマージ前に始めると、後続 PR の base が混線し、前の PR がレビューで変わったときに作り直しになる
- 迷ったら「依存する」とみなし、手順 4 の待機・停止の条件に従う。待たずに進めてよいのは、依存しない根拠を示せるときだけ
- squash merge の場合 `git branch -d` が拒否されることがある。その場合はリモート追跡が消えている（マージ済みの）ことを `gh pr view` で確認したうえで削除してよい
