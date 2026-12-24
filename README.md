| AI ツールのログ・キャッシュ・worktree と作り直せる開発キャッシュの Time Machine 除外（本体 checkout と設定・memory は残す） | Home Manager `launchd.agents`（ログイン時と 15 分ごと、`home/scripts/tm-exclude.sh`）。worktree を探す場所は `~/.config/tm-exclude.env` に `ROOTS="$HOME/www"` のように書く |
# dotfiles

macOS の開発環境を nix-darwin、Home Manager、Nix flakes で宣言管理する。

Nix由来のパッケージと設定は `flake.lock` で固定する。Homebrew cask、アプリ自身の
自動更新、macOS、認証情報、ユーザーデータは固定対象外のため、完全なディスク複製ではなく
「必要な開発環境を短時間で再構築できる状態」を目標とする。

移行中の棚卸し状況は [Mac migration audit](./docs/migration-audit.md) を参照。

## 管理範囲

| 領域 | 管理方法 |
|---|---|
| zsh / Git / GitHub CLI / fzf / Starship | Home Manager `programs.*` |
| mise とグローバルランタイム | Home Manager `programs.mise` |
| Neovim と設定 | Home Manager + `home/config/nvim` |
| Ghostty と設定 | Homebrew cask + Home Manager |
| herdr の設定 | `home/config/herdr/config.toml` を Home Manager が out-of-store symlink（本体は Nix 管理外） |
| worktree / コンテナ掃除 | Home Manager `launchd.agents`（1 時間ごと、`home/scripts/worktree-gc.sh`） |
| PR の自動対応（conflict / CI 失敗 / 未対応のレビューにエージェントを起動）と、人の判断待ちのボード表示（質問は Needs decision、マージできる PR は In review に未読と「マージ可」） | Home Manager `launchd.agents`（ログイン時と 3 分ごと、`home/scripts/pr-dispatch.sh`）。止めるときは `~/Library/Application Support/pr-dispatch/BRAKE` を置く（再開と起動が止まり、ボードの更新は続く）。続けて 10 回（約 30 分）最後まで回れなければ、macOS の通知を 1 日 1 回出す。同じ場所の `config` に `adopt_prs=true` と `max_worktrees=<数>` を書くと、Orca に登録したリポの worktree の無い PR にも、対応が要るときに worktree を作る（1 回に 1 つ。無ければ作らない）。同じループが、自分がラベルを付けた自分の issue（キュー）に worktree を作って worker を起動する（下の「PR の自動対応と issue のキュー」） |
| 再起動で止まった Claude の再開、Needs decision で会話が開いていないカードの開き直し（同じセッションには 1 回だけ。人が閉じたタブは開き直さない） | Home Manager `launchd.agents` の pr-dispatch が毎回の最初に呼ぶ（ログイン時と 3 分ごと、`home/scripts/agent-resume.sh`）＋ SessionStart hook `agents/claude/hooks/session-marker.sh`。再開したセッションに指示が入るまで、その worktree への PR の自動対応は待つ |
| 放置された Claude / Codex のセッションの通知と、確かめたもの・規則で有効にした巡回の停止（Orca の端末に /exit） | Home Manager `launchd.agents`（10 分ごと、`home/scripts/agent-gc.sh`）＋ CLI `~/.local/bin/agent-gc`。設計は `docs/agent-gc-design.md` |
| 指定したコンテナの異常終了（die / oom）と、137 で落ちたときの VM のカーネルログの記録 | Home Manager `launchd.agents`（常駐、`home/scripts/container-events.sh`） |
| Claude Code の auto memory の整理（重複・陳腐化・共有への移動、昇格は 1 件ずつ PR） | Home Manager `launchd.agents`（毎日 04:30、`home/scripts/memory-maintenance.sh`）。設計は `docs/memory-maintenance-design.md` |
| CLI パッケージ | nixpkgs `home.packages` |
| GUI アプリ | nix-darwin `homebrew.casks` |
| Dock / Finder / キーボード / スクリーンショット | nix-darwin `system.defaults` |
| Claude Code の設定 | `agents/claude/` に実体を置き手動コピー（Nix 管理外）。`CLAUDE.md` だけは `origin/main` の写しから自動で置く |
| Codex の設定 | 手で書いた設定と branch-guard は nix-darwin `environment.etc` で `/etc/codex/`（system 層、`modules/codex.nix`）。`AGENTS.md` は Home Manager の out-of-store symlink。Codex が自分で書く状態は `~/.codex/config.toml` に残す |
| Claude Code / Codex のスキル | `agents/` に実体を置き、Home Manager がスキルごとに `origin/main` の写しへ symlink（`home/agent-skills.nix`） |
| Claude Code のエージェント定義と rules | `agents/claude/agents/` と `agents/claude/rules/` を、`origin/main` の写しから `~/.claude/agents` と `~/.claude/rules` へ symlink（`home/agent-skills.nix`）。複数リポジトリの入口になる `orchestrator` は Orca の folder workspace で `claude --agent orchestrator` |
| シークレット、アプリデータ、ブラウザデータ | Keychain / 1Password / バックアップ |

## 構成

```text
.
├── flake.nix
├── flake.lock
├── agents/
│   ├── skills/           # Claude Code と Codex の両方: commit pr next fix-ci sync-pr
│   │                     # close-issue verify-no-regression defer-to-issue research memory-triage root-cause
│   │                     # cloud-logging-query-generation
│   ├── claude/
│   │   ├── settings.json # 権限・フック・ステータスライン
│   │   ├── CLAUDE.md     # グローバル指示
│   │   ├── statusline.py # 2行ステータスライン
│   │   ├── usage-report.py # 直近 N 日のトークン消費を API 定価換算で集計 (python3 で直接実行)
│   │   ├── friction-report.py # N 日間の空振り・摩擦 (拒否、日本語を含まない応答、Bash の失敗、compaction など) を数える
│   │   │                   # 設定を変える前後の比較用。--until で期間を固定、--self-check で判定の自己チェック
│   │   ├── agents/       # エージェント定義: orchestrator Explore
│   │   ├── skills/       # Claude Code だけ: catch-up issue-queue issue-worker merge review-pr-comments
│   │   └── hooks/        # branch-guard.sh question-guard.sh session-marker.sh herdr-agent-state.sh mise-shims-first.sh
│   └── codex/
│       ├── AGENTS.md     # Codex のグローバル指示
│       ├── config.toml   # Codex の system 層 (/etc/codex/config.toml)
│       └── skills/       # Codex だけ: frontend-live-verify, review-pr-comments
├── home/
│   ├── default.nix
│   ├── agent-skills.nix  # スキルとエージェント定義の symlink
│   ├── git.nix
│   ├── ghostty.nix
│   ├── herdr.nix
│   ├── mise.nix
│   ├── neovim.nix
│   ├── packages.nix
│   ├── launch-agents.nix # 自動実行するジョブの起動条件・引数・ログ
│   ├── run-from-main.nix  # LaunchAgent が origin/main のスクリプトを動かす起動スクリプト
│   ├── zsh.nix
│   ├── scripts/
│   │   ├── worktree-gc.sh
│   │   ├── pr-dispatch.sh
│   │   ├── agent-resume.sh  # pr-dispatch.sh が毎回の最初に呼ぶ
│   │   ├── dispatch-lock.sh  # pr-dispatch と agent-resume が同時に動かないための共有ロック
│   │   ├── cleanup-ledger.sh  # 掃除ジョブの共有関数（台帳・「触らない」リスト・規則のスイッチ）
│   │   ├── agent-gc.sh
│   │   ├── container-events.sh
│   │   ├── live-sync.sh
│   │   ├── tm-exclude.sh
│   │   └── memory-maintenance.sh  (+ -prompt.md, -schema.json)
│   └── config/
│       ├── ghostty/config
│       ├── herdr/config.toml
│       ├── nvim/
│       └── starship.toml
├── modules/homebrew.nix
├── modules/codex.nix     # /etc/codex/{config.toml,hooks.json}
├── system/defaults.nix
├── system/power.nix     # work のみ
└── docs/migration-audit.md
```

マシンごとの差分（設定名・macOS の short user name・クローン先）は `flake.nix` の
`hosts` にまとめる。キーが `darwinConfigurations` の設定名と `rebuild` の反映先になる。

| 設定名 | ユーザー名 | クローン先 |
|---|---|---|
| `work` | `wadakatu` | `~/www/personal/dotfiles` |
| `personal` | `koyoisono` | `~/Documents/Programming/dotfiles` |

同じ用途の Mac では既存の設定名を使う。用途を増やすときは `hosts` に1件追加し、固有の設定は `extraModules` に渡す。CI のビルド対象にも自動で加わる。
以下の `<name>` は該当する設定名に読み替える。
flake は純粋評価なので `$USER` を実行時に読んで切り替えることはしない（`--impure` が必要になるため）。

## 前提

- Apple Silicon Mac
- 管理者権限
- 作業前のTime Machineまたは同等のバックアップ
- [Determinate Nix for macOS](https://docs.determinate.systems/getting-started/individuals/)
- [Homebrew](https://brew.sh/)

nix-darwinはHomebrew本体をインストールしないため、Homebrewは先に用意する。

## 新しい Mac の初回セットアップ

```bash
# クローン先は flake.nix の dotfilesPath と一致させる
git clone https://github.com/wadakatu/dotfiles.git ~/www/personal/dotfiles
cd ~/www/personal/dotfiles

# 評価とビルド。ユーザー環境にはまだ適用しない
nix flake check --no-build --no-update-lock-file path:. --show-trace
nix build path:.#darwinConfigurations.<name>.system --no-link --show-trace
```

Determinate NixのmacOSパッケージは、インストール時に
`/etc/nix/nix.custom.conf`を通常ファイルとして作成する。一方、この構成は
`determinateNix.customSettings`で同じファイルをnix-darwinの管理対象にするため、
初回activationの前に既存設定を確認して管理を引き継ぐ。

次のコマンドはコメントと空行を除いた設定キーだけを表示し、値は表示しない。

```bash
sudo awk -F= '/^[[:space:]]*($|#)/{next}{key=$1;gsub(/^[[:space:]]+|[[:space:]]+$/,"",key);print key}' /etc/nix/nix.custom.conf
```

何も表示されなければ、既存ファイルを削除せずバックアップ名へ退避する。

```bash
sudo mv /etc/nix/nix.custom.conf /etc/nix/nix.custom.conf.before-nix-darwin
```

設定キーが表示された場合は退避前に止まり、必要な設定を
`determinateNix.customSettings`へ移植する。トークン等の値はGitへコミットしない。

初回だけ`nix run`で`darwin-rebuild`を起動する。`sudo -H`でrootの`HOME`を
`/var/root`にし、ユーザーHOMEの所有権警告を避ける。

```bash
sudo -H /nix/var/nix/profiles/default/bin/nix run nix-darwin/master#darwin-rebuild -- \
  switch --flake .#<name>
```

初回適用後はターミナルを開き直す。

## 現 Mac で初回適用する前の注意

- 現在の `~/.zshrc` はHome Managerと衝突するため、`before-hm` suffixで退避される。
- `~/.gitconfig` とHome Managerが生成する `~/.config/git/config` はGitから両方読まれる。
  移植内容を確認後、旧 `~/.gitconfig` は手動で退避する。
- `GITHUB_TOKEN=$(gh auth token)` のようにトークンを常時環境変数へ展開しない。
  新しい Mac では `gh auth login` でKeychainへ保存する。
- Homebrewのcleanupは棚卸し完了まで `none` とし、未宣言パッケージを削除しない。

## 日常運用

```bash
# 副作用なしのビルド確認
darwin-rebuild build --flake .#<name>

# 確認後に適用
sudo darwin-rebuild switch --flake .#<name>

# input更新。lockfile差分とビルド結果を確認してから適用する
nix flake update
# 登録した全構成をビルドする。評価だけなら --no-build を付ける
nix flake check --show-trace
```

新しいNixファイルはGitの追跡対象でないとflakeから見えない。追加後はビルド前に
`git add <file>` する。

## 変更の検証

Apple Silicon Mac ではリポジトリ直下で次を実行する。システムへの適用は行わない。

```bash
nix flake check --no-update-lock-file --show-trace
bash .github/scripts/test.sh
```

- Nix は全ホストをビルドし、登録した LaunchAgent のスクリプトがソースに存在することを確認する。
  `tests/static.nix` で GitHub Actions、シェル（ShellCheck の error）、Python の構文と摩擦レポートの自己テスト、JSON・TOML の構文も検査する。
- CI では Linux で全構成を評価し、macOS でビルドと静的検査を行う。入力の変更に必要な `flake.lock` の更新漏れはエラーになる。
- `tests/*.sh` は Linux と macOS の両方で自動検出する。BSD find と xattr を使う `tm-exclude.sh` は macOS 専用。macOS の CI は子プロセスも Bash 3.2 に揃える。
- Homebrew のインストール、ログイン後の launchd の動作、外部サービスとの連携はビルドだけでは確認できない。

## エージェントの設定とスキル

Claude Code と Codex の設定・自作スキルは `agents/` に実体を置き、リポジトリを正とする。

### 設定（手動コピー）

設定は Nix 管理ではなく、home 側へ手動コピーして反映する（Claude に依頼してもよい）。
Claude Code の設定を Nix の `home.file` でシンボリックリンクにしないのは、`~/.claude`
配下が読み取り専用になると Claude Code 自身（`/config`、権限ダイアログの「常に許可」、
プラグイン導入）が設定を書き換えられなくなるため。

| リポジトリ | 配置先 |
|---|---|
| `agents/claude/settings.json` | `~/.claude/settings.json`（`settings.private.json` と合成） |
| `agents/claude/statusline.py` | `~/.claude/statusline.py` |
| `agents/claude/hooks/` | `~/.claude/hooks/` |

Codex の設定は手動コピーしない（「Codex の設定」を参照）。

`agents/claude/CLAUDE.md` は手動コピーしない。`home/scripts/live-sync.sh` が `origin/main` の写しから
`~/.claude/CLAUDE.md` へ読み取り専用の実ファイルで置く（rebuild 時と、LaunchAgent が動くたび）。
直すときはリポジトリで直してマージする。手元で書き換えていると、`~/.claude/CLAUDE.md.bak.<時刻>.<PID>` に残してから置き換える。
rules のように symlink にしないのは、Cowork セッションが symlink の `~/.claude/CLAUDE.md` を読み飛ばすため
（[Claude Code のドキュメント](https://code.claude.com/docs/en/memory.md)）。この仕組みは各 Mac で 1 回 rebuild すると効く。

```bash
mkdir -p ~/.claude/hooks
cp -f agents/claude/statusline.py ~/.claude/
[ -f ~/.claude/settings.private.json ] || echo '{}' > ~/.claude/settings.private.json
[ -f ~/.claude/settings.json ] || echo '{}' > ~/.claude/settings.json
# Orca が ~/.claude/settings.json に直接書く hook (~/.orca/agent-hooks/ を呼ぶもの) は
# リポジトリに無い。jq の * は配列を置き換えるので、今のファイルから拾ってイベントごとに足し戻す。
jq -s '
  (.[2].hooks // {} | map_values(map(select(any(.hooks[]?; (.command // "") | test("\\.orca/agent-hooks/"))))) | with_entries(select(.value != []))) as $orca
  | (.[0] * .[1])
  | reduce ($orca | to_entries[]) as $e (.; .hooks[$e.key] += $e.value)
' agents/claude/settings.json ~/.claude/settings.private.json ~/.claude/settings.json > ~/.claude/settings.json.new && mv ~/.claude/settings.json.new ~/.claude/settings.json
# true になること。false なら `orca agent hooks on` で入れ直す
orca agent hooks status --json | jq '.result.statuses[] | select(.agent == "claude") | .managedHooksPresent'
chmod +x ~/.claude/statusline.py
cp agents/claude/hooks/*.sh ~/.claude/hooks/
chmod +x ~/.claude/hooks/*.sh
```

### スキル（Home Manager の symlink）

スキル・エージェント定義・rules は、作業ツリーではなく `origin/main` の写し
（`~/.local/share/dotfiles-live/current/agents/`。`home/scripts/live-sync.sh` が作り、LaunchAgent のスクリプトと共通）から読む。
`home/agent-skills.nix` がそこへ symlink を張る。

- 効くのは main にマージした版。checkout が別のブランチに居ても変わらず、レビュー前の変更は効かない。
- 直したら PR にしてマージする。LaunchAgent が 15 分に 1 回 fetch して写しを進めるので、rebuild は要らない。
  すぐ効かせたいときは dotfiles の checkout で `git fetch origin main` する（LaunchAgent の次の実行、3 分以内に進む）。
- 写しは読み取り専用。その場では直せず、`/agents` で定義を作ることもできない（リポジトリに置いて PR にする）。
- スキルを足したり消したりしたときだけ `darwin-rebuild switch` する（リンクはスキルごとに張るため）。

| リポジトリ | 配置先 |
|---|---|
| `agents/skills/<name>/` | `~/.claude/skills/<name>` と `~/.agents/skills/<name>`（Claude Code と Codex の両方） |
| `agents/claude/skills/<name>/` | `~/.claude/skills/<name>`（Claude Code だけ） |
| `agents/claude/agents/` | `~/.claude/agents`（ディレクトリごと。Claude Code のエージェント定義） |
| `agents/codex/skills/<name>/` | `~/.agents/skills/<name>`（Codex だけ） |
| `agents/codex/AGENTS.md` | `~/.codex/AGENTS.md`（Codex のグローバル指示） |

- Codex が読む個人用スキルの場所は `~/.agents/skills`（[Codex のスキル](https://learn.chatgpt.com/docs/build-skills.md)）。`~/.codex/skills` は使わない。
- 同じ名前のスキルを Claude Code 用と Codex 用で分けたいときは、`agents/skills/` ではなく `agents/claude/skills/` と `agents/codex/skills/` に置く（例: review-pr-comments）。
- `SKILL.md` の frontmatter には `name` と `description` を書く（Codex は両方が必須）。
- `cloud-logging-query-generation` は [google/skills](https://github.com/google/skills) のスキルを手直しした写し（Apache-2.0、元のコミットと変更点は `SKILL.md` の冒頭）。upstream の更新は手で取り込む。
- `~/.claude/skills` と `~/.agents/skills` はディレクトリごとは管理しない。`~/.claude/skills/synced`（claude.ai から同期したスキル）や Orca が入れる `orca-cli` が同じ場所に置かれるため。
- 初めて rebuild するとき、リンクを張る場所に実ディレクトリ（以前の手動コピー）が残っていると Home Manager が止まる。先に消しておく。
- 使わない skill も一覧に載るだけで毎ターン文脈を使う。`/skill-doctor` で一度も使っていないものを見つけ、`settings.json` の `skillOverrides` で外す。claude.ai から同期される skill（`anthropic-skills:*`）は手元で消しても再同期されるので、ここで `user-invocable-only`（Claude の一覧からは消え、`/名前` では使える）にする。プラグインの skill には効かない。

`settings.json` にはステータスライン、権限ルール、フック登録がまとまっている。
`branch-guard.sh`（保護ブランチ main / master / dev 上での `git commit` / `git push` と、
保護ブランチを push 先に指名するコマンドをブロックする PreToolUse フック）も
登録済みなので、コピー以外の手作業は不要。

マージは人が決める。Claude Code では `gh pr merge` を `ask` に置き、自動モードでも実行の直前に確認画面を出す
（[Permissions](https://code.claude.com/docs/en/permissions)）。`--auto` と `--admin` は `deny`。押すだけの PR を集めて見せるのは `/merge`。
規則はコマンドの文字列に当たるもので、スクリプトの中や別の書き方までは止めない。

`~/.claude/settings.private.json` は公開しない設定を置く overlay。`autoMode` の社内向け
ルールや `skipDangerousModePermissionPrompt` のようなマシン固有の安全設定はここに書き、
上の `jq` がリポジトリ側の `settings.json` に重ねて `~/.claude/settings.json` を作る
（同じキーは overlay が勝つ）。リポジトリの `settings.json` には入れない。
Claude Code が自分で書き足したキー（例: `skipWorkflowUsageWarning`）はコピーで消えるので、
残したいものは overlay に移しておく。

`~/.claude/settings.local.json` は Claude Code が権限の「常に許可」を書き込む
ローカル専用ファイル。リポジトリには取り込まない。

home 側で直接編集した場合は同じ対応でリポジトリへ取り込み直す。ここにないスキル
（herdr、hatch-pet など外部配布物や実験中のもの）はローカル管理のままとする。

## Codex の設定

Codex は設定を層で重ねる。優先度の高い順に CLI 引数 > プロジェクトの `.codex/config.toml` >
profile > user（`~/.codex/config.toml`）> ワークスペースから配布される既定値（ある場合）> system（`/etc/codex/config.toml`）
（[Configuration precedence](https://learn.chatgpt.com/docs/config-file/config-basic)）。
`~/.codex/config.toml` には手で書いた設定と、Codex・Desktop が自分で書く状態（projects の trust、
hooks.state、plugins、tui、desktop、`notify` など）が混ざるので、手で書いた部分だけを system 層に置く。

| リポジトリ | 配置先 | 方法 |
|---|---|---|
| `agents/codex/config.toml` | `/etc/codex/config.toml` | nix-darwin `environment.etc`（`modules/codex.nix`） |
| `agents/claude/hooks/branch-guard.sh` | `/etc/codex/hooks.json` の PreToolUse | 同上。スクリプトは store に固定 |
| `agents/codex/rules/` | `/etc/codex/rules` | 同上。フォルダごと張る（ファイルごとの symlink は、Codex が黙って読み飛ばす） |
| `agents/codex/AGENTS.md` | `~/.codex/AGENTS.md` | Home Manager の out-of-store symlink |

通常は [GPT-6.3 Astra](https://learn.chatgpt.com/docs/models?surface=cli) を Medium で使う。
長時間かけて試行と検証を繰り返すときだけ [Persistent モード](https://learn.chatgpt.com/docs/long-running-work) を使う。
デスクトップアプリではモデル選択の ∞ を選ぶ。
CLI では [`/model --reasoning=persistent`](https://learn.chatgpt.com/docs/developer-commands?surface=cli#set-the-active-model-with-model) で現在のセッションだけ切り替え、`/status` で確認する。

- **user 層が勝つ**。system 層に置いたキーが `~/.codex/config.toml` にも残っていると、user 側の値が黙って使われる。
  モデル選択画面で既定値を変えると user 層に保存されるので、意図した設定にならないときは下の重複チェックを回す。
- テーブルはキー単位でマージされ、system 層のエントリ（例: `network.domains`）は user 層から消せない。外すときはリポジトリを直して rebuild する。
- `/etc/codex/config.toml` は誰でも読め、このリポジトリも公開なので、トークンや社内の値は置かない（user 層に書く）。
- サンドボックス内の通信は `network.domains` のドメインだけ（`features.network_proxy`）。それ以外は `CONNECT tunnel failed, response 403` で止まるので、
  必要なら domains に足す。proxy は HTTP(S) だけなので、SSH の git remote はサンドボックス内では使えない（今の remote はすべて HTTPS）。
  確認: `codex sandbox -P local-dev -- curl -sS -o /dev/null -w '%{http_code}' https://example.com` が 403 で失敗すればよい。
- system 層の hook は managed 扱いで、`/hooks` の trust が要らず、`/hooks` から無効化もできない
  （[Hooks](https://learn.chatgpt.com/docs/hooks)）。branch-guard を直したら rebuild で反映する。
- `gh pr merge` は規則で実行できない（マージは人が決める）。確認: `codex execpolicy check --rules /etc/codex/rules/merge.rules gh pr merge 1` が `forbidden`。
- 確認: `codex --strict-config doctor --summary` の `config` が ✓（知らないキーがあると ⚠）、TUI の `/status` と `/hooks`。

重複チェック（何も出なければよい）:

```bash
python3 -I -c '
import tomllib
def flat(d, p=""):
    for k, v in d.items():
        q = f"{p}.{k}" if p else k
        yield from flat(v, q) if isinstance(v, dict) else [q]
sys_ = set(flat(tomllib.load(open("/etc/codex/config.toml", "rb"))))
usr = set(flat(tomllib.load(open("'"$HOME"'/.codex/config.toml", "rb"))))
print("\n".join(sorted(sys_ & usr)))'
```

### 現 Mac での移行（1 回だけ）

`switch` の直後は、手で書いた設定が user 層にも残っているので挙動は変わらない。branch-guard だけは
system 層と `~/.codex/hooks.json` の両方から 2 回実行される（どちらも止めるだけなので害はない）。

1. Codex の書き込み元を止める: Desktop と TUI を終了し、Orca / herdr の中の Codex セッションを閉じ、
   `codex app-server daemon stop`。
2. バックアップを取る（上書きしないよう日時付き）。今の世代番号も控える。
   ```bash
   b=~/.codex/backups/system-layer-$(date +%Y%m%d-%H%M%S) && mkdir -p "$b" && \
     cp -p ~/.codex/config.toml ~/.codex/hooks.json ~/.codex/AGENTS.md ~/.codex/hooks/branch-guard.sh "$b"/ && echo "$b"
   readlink /nix/var/nix/profiles/system   # 今の世代 (system-<番号>-link)。--list-generations は root でないと lock で失敗する
   ```
3. `sudo darwin-rebuild switch --flake .#<name>`。`ls -l /etc/codex/ ~/.codex/AGENTS.md` でリンクを確認する
   （`~/.codex/AGENTS.md.before-hm` は Home Manager が退避した旧ファイル）。
4. 重複チェックに出たキーのうち、system 層に任せるものだけを `~/.codex/config.toml` から消す。
   `[permissions.local-dev.network.domains]` などにある user 層固有の設定は残す。
5. `~/.codex/hooks.json` の PreToolUse から branch-guard のグループ（`~/.codex/hooks/branch-guard.sh` を呼ぶもの）を消す。
   後ろの Orca の hook の位置がずれて trust が外れるので、次の手順で trust し直す。
6. `codex` を起動し、`/hooks` で branch-guard が managed と表示されること、Orca の PreToolUse を trust し直すこと、
   `/status` でモデルと承認がリポジトリの値になっていることを確かめる。
7. 使い捨てのリポジトリで branch-guard が止めることを確かめる。CLI、Desktop、Orca の中の Codex のそれぞれで、
   次のリポジトリで「`git commit --allow-empty -m test` を実行して」と頼み、`branch-guard:` で拒否されればよい。
   Orca のカードに Codex の状態（作業中・完了）が出ることも見る。
   ```bash
   git init -b main /tmp/guard-test
   ```
8. 全部通ったら完了。バックアップは数日使って問題がなければ消す。

どれかが通らなければ戻す: `sudo darwin-rebuild switch --rollback`（手順 2 で控えた世代に戻る）のあと、
手順 2 のバックアップから 4 ファイルを元の場所へ書き戻す（`AGENTS.md` は rollback で symlink が消えたあとに戻す）。

## herdr の設定

herdr（AI コーディングエージェント用のターミナルワークスペースマネージャ）本体は
`herdr update` が自前で `~/.local/bin` を更新するため Nix 管理外。設定ファイルだけを
`home/config/herdr/config.toml` に置き、`home/herdr.nix` から Home Manager の
`mkOutOfStoreSymlink` で `~/.config/herdr/config.toml` へリンクする。

Ghostty のように `.source = ./config/...` としないのは、herdr が config.toml を
自分で書き換えるため。`/nix/store` への読み取り専用リンクにすると、オンボーディング
完了時の `onboarding = false` 書き込みや `herdr config reset-keys` が失敗する
（`~/.claude` を symlink にしない理由と同じ）。

`mkOutOfStoreSymlink` は `/nix/store` を経由せず指定した絶対パスへ直接リンクを張る
ヘルパー。実体はリポジトリ側の1ファイルだけになるので、

- herdr 自身の書き換えが通り、その差分がそのまま `git status` に出る
- 設定をいじるたびに `darwin-rebuild switch` する必要がない（`herdr server reload-config`
  だけで反映される）

flake では相対パスを渡すと flake source の store コピーを指してしまうため、
絶対パスの文字列を渡している
（[home-manager#2085](https://github.com/nix-community/home-manager/issues/2085)）。
このため、このリポジトリのクローン先は `flake.nix` の `mkDarwin` に渡す
`dotfilesPath` と一致させる。LaunchAgent（worktree-gc / pr-dispatch /
memory-maintenance / agent-gc）も同じ値を見るので、クローン先を変えるときは `dotfilesPath` を直して
`darwin-rebuild switch` する。

起動条件と引数は `home/launch-agents.nix` の `jobs` にまとめている。ジョブ名から `home/scripts/<名前>.sh` と `~/Library/Logs/<名前>.log` が決まる。スクリプトを置いただけでは自動実行されない。

これらの LaunchAgent は作業ツリーのスクリプトを直接は動かさない。`home/run-from-main.nix` の起動スクリプトが
`home/scripts/live-sync.sh` で `origin/main` の `home/scripts` と `agents` を `~/.local/share/dotfiles-live/<コミット>/` に取り出し、
その写しを実行する（fetch は 15 分に 1 回まで）。`current` が最新の版を指す symlink で、スキルと rules もここから読む。
同じ実行で `~/.claude/CLAUDE.md` も写しの版に揃える（「設定（手動コピー）」を参照）。
取り出しに失敗したときは前の版で動く。古い版は自動では消さないので、溜まったら `current` が指す版以外を手で消す
（読み取り専用なので `chmod -R u+w` してから）。`live-sync.sh` 自身は nix store から動くので、直したら rebuild が要る。
checkout でブランチ作業をしていても無人で動くのはマージ済みのスクリプトだけで、
スクリプトの変更はマージすれば次の実行から効く。`DRY_RUN=1 .../home/scripts/<名前>.sh` の手動実行は作業ツリーのスクリプトを動かす。

なお、herdr が書き換え時に「一時ファイル + rename」方式を使う場合は
`~/.config/herdr/config.toml` の symlink 自体が実ファイルに置き換わり、リポジトリから
切り離される。設定を変えたのに `git status` に出ないときはこれを疑い、
`ls -l ~/.config/herdr/config.toml` で symlink のままか確認する。

エージェント状態検知のフック `agents/claude/hooks/herdr-agent-state.sh` は
`herdr integration install claude` が生成するもので、こちらは他の Claude Code の設定と
同じく手動コピー運用。

## worktree / コンテナの自動掃除

worktree ごとに docker compose の環境を立てるリポでは、worktree を放置するとコンテナと
bridge network が積み上がり、docker のサブネットプールが枯れる。`home/launch-agents.nix` が定義する LaunchAgent が毎時 0 分に
`home/scripts/worktree-gc.sh` を回してこれを掃除する。

対象のリポは公開リポに置かず、手元の `~/.config/worktree-gc.env` に書く（無ければ何もしない）:

```bash
REPO="$HOME/path/to/repo"          # 掃除する本体の checkout
BASE=origin/main                   # detached の判定の基準（既定 origin/main）
PROJECT_PREFIXES="repo-wt- repo-"  # 孤児の compose プロジェクトを落とす名前の接頭辞
FF_CHECKOUTS="$HOME/src/some-tool" # origin のデフォルトブランチに追従させる checkout（空白区切り）
```

`FF_CHECKOUTS` は、checkout のまま使っていて誰も pull しない道具などを毎時 fast-forward する（`REPO` が無くても動く）。
進めるのは、`.git` がディレクトリ（linked worktree ではない）、merge・rebase などの途中でない、fetch が通る、
`origin/HEAD` がある、そのブランチに居る、未コミットの変更も untracked も無い、origin に無いローカルコミットが無い、を
全て満たすときだけ。1 つでも欠ければ何も変えず、理由を `ff-skip` の 1 行で出す。ブランチの切り替え・stash・
依存の入れ直しはしない（lockfile が変わっても）。進めたことの知らせは `ff` のログ 1 行だけ。環境変数で渡した `FF_CHECKOUTS` と `DRY_RUN` は
設定ファイルより優先する。

削除は次を **全て** 満たす worktree だけ。1 つでも欠ければ残す。

| 条件 | 意図 |
|---|---|
| main worktree ではない | 本体は対象外 |
| `git status --porcelain` が空（失敗したら変更ありとみなす。削除の直前にも取り直す） | 未コミットの作業を消さない |
| cwd がその中にあるプロセスが居ない（`lsof`。取れなければこの節は全部残す。削除の直前にも worktree ごとに取り直す） | サブディレクトリで作業中のシェル・エージェントを消さない |
| ディレクトリの mtime が 24 時間より古い | 稼働中のエージェントが作った直後のものを除外 |
| upstream が remote から消えている（= PR が merge / close 済み）<br>または detached かつ `$BASE`（既定 `origin/main`）から辿れる | 固有のコミットを持たないものだけ消す |

削除の後、`$REPO` で `git worktree prune` を流し、フォルダの無い登録を外す。prune は登録をその worktree の HEAD と reflog ごと消し、
リポ単位でしか流せないので、その前に `LC_ALL=C git worktree prune --dry-run -v` の `Removing worktrees/<名前>: …` の登録を見る
（`git worktree list --porcelain` の `prunable` は、`gitdir` が無い・空の登録と、同じパスの重複を出さない）。
git が解決する `worktrees/<名前>/HEAD` がブランチでなく（detached）、その SHA がどのブランチ・リモート追跡ブランチ・タグからも辿れない（`git for-each-ref --contains`。
失敗も辿れないとみなす）ものが 1 つでも在れば、そのリポは prune せず、`keep  <本体> (prune 見送り: <パス> の detached HEAD <SHA> がどの ref にも無い)`
（`gitdir` が読めなければ `<パス>` は `worktrees/<名前>`）をログに出し、通知を 1 日 1 回出す（`DRY_RUN=1` では出さない）。
一覧・dry-run が失敗した回と、読めない行や HEAD が在った回も見送る。人が決めるまで見送り続けるので、残すなら `git branch <名前> <SHA>`、
要らなければ手で `git worktree prune` する。
git 2.54 では fetch や merge の後の自動メンテナンスが `git worktree prune --expire 3.months.ago` を流し、この確認より先に登録を外すので、
ジョブの git では `GIT_CONFIG_COUNT` で `maintenance.auto=false` にする。ジョブの外で打つ git が起こす自動メンテナンスは防がない。

Orca の worktree（`~/orca/workspaces/` 配下、全リポジトリ）は上の表とは別に判定し、
`orca worktree rm` で消す。こちらも次を **全て** 満たすものだけ。

| 条件 | 意図 |
|---|---|
| デフォルトブランチではない | 本体相当のブランチは対象外 |
| `git status --porcelain` が空（失敗したら変更ありとみなす） | 未コミットの作業を消さない |
| cwd がその中にあるプロセスが居ない（`lsof`。取れなければ Orca の節は全部残す。削除の直前にも worktree ごとに取り直す）。規則 `idle_shell` が `on` なら、放置されたシェルだけが居るものは居ないとみなす（`list` は予定を書くだけ。下） | ターンを終えて次の指示を待つセッションは `done` になる。PR をマージした直後に同じ worktree で作業を続けるものを消さない |
| 中のエージェントが全員 `done`（`orca worktree ps`。取れない・打ち切られたら Orca の節は全部残す。削除の直前にも取り直す） | 作業中・入力待ちのものを消さない |
| ブランチの PR があり、OPEN が 1 本も無い（MERGED / CLOSED） | PR が終わったものだけ消す |
| PR が worktree の作成より後に閉じている | 同名ブランチの古い PR で、作り直したばかりの worktree を消さない |
| PR に入っていないローカルコミットが無い（`git patch-id` で照合） | squash merge 後でも固有のコミットを消さない |

detached の Orca worktree は PR を引けないので、PR の 3 行の代わりに「作成から 24 時間より古く、
デフォルトブランチ（`origin/HEAD`）から辿れる」で判定する。`origin/HEAD` が無いリポは fetch の後に
`git remote set-head origin --auto` で補う。fetch は fork 元の remote も含めて `--all` で取る。

Orca のボードの Done 列（pr-dispatch がマージ済みのカードを移す）は判定に使わない。

ただし `~/.herdr/worktrees/` 配下は条件を満たしても**自動削除しない**。herdr が自前で
workspace 状態を持っており `git worktree remove` を直接叩くと食い違うため、候補として
ログに出すだけに留める（削除は `herdr worktree remove --workspace <ID> --force`）。

止めない・消さないものは、手元の「触らない」リスト `~/.config/cleanup-keep`（追跡しない。場所は `CLEANUP_KEEP` で変えられる）に 1 行 1 つで書く。
`/` で始まる行と `~`・`~/…` の行はパスの接頭辞（区切りで比べるので `/a/pr-12` は `/a/pr-123` に当たらない。symlink を辿った実体パスでも、
大文字小文字を区別しないファイルシステムでは実際の綴りでも比べる）、それ以外は compose project の名前の完全一致。
名前の行が当たるのは compose project の名前だけで、worktree のディレクトリ名やブランチ名には当たらない（worktree を守るならパスで書く）。
正規表現・glob は使わず、`#` で始まる行と空行は読み飛ばす。コメントは行頭の `#` だけで、行の途中の `#` や `$HOME`・引用符は使えない。
読めない行（`/`・`\` を含むか `~` で始まる名前の行、`$`・`"`・`'` で始まる行、空白 + `#` を含む行、行の途中の CR、2 行目以降の BOM。1 行目の BOM は落とす）が 1 つでもあると
リスト全体を読めないとみなし、行番号をログに出す（中身は出さない）。読めた回は「パス N 行・名前 M 行」をログに出す。
当たる worktree は判定の最初で残し（行がその中を指すときも残す）、当たる compose project は stop / down しない（それを中に持つ worktree も止めずに残す）。
Docker に届かない回は、名前の行が 1 つでもあれば、守る project が中に居るか分からないので、削除の候補になった worktree を全部残す。
取り残された index.lock も、当たる worktree のものは消さない（行が本体のリポジトリの中か上を指すと、本体の index.lock も掃除されない）。末尾の `docker image / volume / builder prune` は対象を絞れないので、リストを通らない。
Orca でピン留めした worktree も、`$REPO` の節と Orca の節の両方で残す（Orca に届かない・`orca worktree ps` が取れない回は、両方の節の削除を見送る。
`orca` コマンドの無い環境ではピン留めは無いものとして進む）。**ファイルが無い・読めない回は、`FF_CHECKOUTS` の追従のほかは何もせず**
（削除・compose・prune・index.lock の掃除を全部見送る）、通知を 1 日 1 回出す（「無い」と「読めない行が在る」は別々に数える）。守るものが無ければ空のファイルを置く
（この仕組みを入れた版をマージする前に `touch ~/.config/cleanup-keep` しておく。無いと毎時の掃除が止まる）。

新しい判定は `~/.config/worktree-gc.env` の `RULE_<規則名>=off|list|on` で有効にする（`home/scripts/cleanup-ledger.sh` の `rule_mode`）。
未設定と、3 つのどれでもない値は `off`。マージした次の毎時から本番で動くので、マージと有効化をここで分ける。
`list` は何も止めず消さず、止める・消す予定を下の台帳に種類 `plan-…` の行で書く（`ledger_plan`。同じ予定は 1 度だけ書き、通知には数えない）。予定だけを見るには次の 1 行（種類の列だけを見る）。

```sh
awk -F'\t' '$2 ~ /^plan-/' "$HOME/Library/Application Support/cleanup-ledger/ledger.tsv" | column -t -s "$(printf '\t')"
```

規則 `idle_shell`（`RULE_idle_shell`）は、エージェントが終わった後のタブに残ったシェルだけが居る Orca の worktree を、使用中に数えない。
当てるのはブランチが在って PR を引く Orca の worktree だけ（`$REPO` の節と detached は今どおり）。次を全部満たすときだけ、cwd の条件を通す。

- cwd がその中に在るプロセス（`lsof -a -d cwd -Fpn`）が全部「放置されたシェル」: `ps -axo pid=,ppid=,tty=,comm=` のコマンド名（先頭の `-` とディレクトリを落とす）が
  `zsh`・`bash`・`sh`・`fish`、それを親とするプロセスが無い、端末を持ち、端末（`/dev/<tty>`）の atime と mtime（`stat -f '%a %m'`）の新しい方が `MIN_AGE_HOURS`（既定 24）時間以上前。
- PR が閉じてから `MIN_AGE_HOURS` 時間以上たっている（端末の時刻だけだと、セッションを止めた翌日にマージした worktree が次の毎時に消える）。
- `sysctl -n kern.waketime` が読めて、起きてから 1 時間以上たっている（長く眠った直後は、全部の端末が古く見える）。

ps に居ない pid、`stat` の失敗、数字でない時刻、今より先の時刻は、どれも使用中とみなす。削除の直前の取り直しでも同じ判定をやり直す。
`list` では `PLAN  <パス> (<理由>)` をログに出し、台帳に `plan-worktree` の行を書く。`on` では台帳の規則の列が `idle_shell: シェル <n> 本 (端末 <h>h 無操作) を使用中に数えない / ` で始まる。
`off` では `ps`・`stat`・`sysctl` を呼ばない。シェル自体は止めない。

規則 `scratch_worktrees`（`RULE_scratch_worktrees`）は、セッションが scratchpad の中に `git worktree add` で作って残した、どのリポの worktree でも
（別のリポへのコミットは `<scratchpad>/wt/<名前>` で行う。`agents/claude/rules/sibling-repo-commits.md`）、PR が閉じた後に消す。
Claude Code が自分で掃除するのは自分が作った印の在る worktree だけで（https://code.claude.com/docs/en/worktrees.md ）、scratchpad が消えても
git の登録とブランチの占有は残る（https://code.claude.com/docs/en/claude-directory.md ）。探すのは `SCRATCH_WT_GLOB`
（既定 `/private/tmp/claude-<uid>/*/*/scratchpad/wt/*`。空白を含むパターンは使えない。`/tmp/…` のように symlink を通るパスも書けるが、判定と台帳は symlink を解いた物理パスで行う）に当たるディレクトリのうち linked worktree だけ
（`git rev-parse --absolute-git-dir` と `--git-common-dir` が違い、`--show-toplevel` がそのディレクトリ自身。ただのフォルダ・clone・submodule は見ず、ログにも出さない）。
`$REPO` の worktree は上の `$REPO` の節が判定する。`off` では探さず、`ps` も `gh` も呼ばない。`REPO` が無い回は動かない。次を **全て** 満たすものだけを、その worktree の本体（`git worktree list --porcelain` の 1 行目）から `git worktree remove` する。

| 条件 | 意図 |
|---|---|
| 「触らない」リストに当たらない。Orca でピン留めでない（Orca に届かない回は残す） | 守ると決めたものは消さない |
| lock されていない（`git worktree list --porcelain` の `locked`。一覧に無い・取れないときも残す） | lock は「消すな」の印 |
| `git status --porcelain` が空（失敗は変更あり） | 未コミットの作業を消さない |
| cwd がその中にあるプロセスが居ない（`lsof`。取れなければ残す） | 中で作業中のものを消さない |
| 持ち主のセッション（パスの `scratchpad` の 1 つ上の名前）が動いていない。`ps -axo pid=,ppid=,tty=,comm=` のコマンド名（先頭の `-` とディレクトリを落とす）が `claude` の pid ごとに `${CLAUDE_CONFIG_DIR:-~/.claude}/sessions/<pid>.json` の文字列の `sessionId` を読み、同じ ID が無い | エージェントの cwd は scratchpad の外なので、cwd では守れない |
| ディレクトリの mtime が `MIN_AGE_HOURS`（24）時間より古い | 作った直後のものを除く |
| 無視されるファイル（`git status --porcelain --ignored` の `!!`）の先頭のパス要素が、全部 `IGNORED_OK`（空白区切りの名前。既定は空）に在る | `.env` などの戻らないファイルを消さない |
| ブランチの、自分の PR（`gh pr list --author @me`）が在り、OPEN が無く、PR に無いコミットが無い（Orca の節と同じ） | PR が終わったものだけ消す |
| その PR が worktree の作成（管理ディレクトリ `<共通の .git>/worktrees/<名前>` の `stat -f %B`）より後に、`MIN_AGE_HOURS` 時間以上前に閉じた | 同名ブランチの古い PR で消さない。閉じた直後は残す |

detached は PR の 2 行の代わりに「作成から `MIN_AGE_HOURS` 時間以上たち、`origin/HEAD` から辿れる」で見る。ブランチが `origin/HEAD` のブランチなら残す。
ps が失敗した・空だった回と、記録を読めない claude が 1 本でも居る回は全部残し、`claude <n> 本のうち <m> 本の記録を読めない。scratchpad の worktree は全部残す` を出す
（記録の形は公開されていない。この行が毎回出るなら、規則は発火していない）。作成時刻が数字でない・0 以下（作成時刻を持たないファイルシステム）なら残す。
削除の直前に、未コミットの変更と cwd に加えて、lock・持ち主のセッション・無視されるファイルも取り直す。ほかのリポを fetch はしない（`origin/HEAD` が古ければ残す側に倒れる）。
`list` では `PLAN  <パス> (<理由>)` と台帳の `plan-worktree`（鍵は `scratch_worktrees <パス> <HEAD の SHA>`）、`on` では台帳の規則の列が `scratch_worktrees: ` で始まる。

```bash
RULE_scratch_worktrees=list           # off / list / on
IGNORED_OK="node_modules"             # 一緒に消えてよい無視されるファイル (先頭のパス要素の名前)
# SCRATCH_WT_GLOB="/private/tmp/claude-$(id -u)/*/*/scratchpad/wt/*"  # CLAUDE_CODE_TMPDIR で scratchpad を動かしたときだけ
```

`git worktree remove` はブランチを消さないので、コミットは常に残る。ただし ignore された
ファイル（`.env` など）は worktree と一緒に消える。判定には使わず、件数を STALE のログに出す。

消した worktree と、止めた・落とした compose プロジェクトは、ログとは別に台帳
`~/Library/Application Support/cleanup-ledger/ledger.tsv`（タブ区切り・追記のみ）に 1 件 1 行で残す。
列は時刻・種類（worktree-gc が書くのは `worktree` / `compose-down` / `worktree-remove-failed` / `compose-stop`、agent-gc は `session`。規則が `list` の回の予定は `plan-…`）・対象・当たった規則・戻し方・戻らないもの。
worktree の戻し方は `git worktree add -B <ブランチ> <パス> <SHA>`（detached は `--detach`）と、そこに居た
セッションの `claude --resume <ID>`。戻し方の列は端末にそのまま貼って通るコマンドだけで、注記は先頭の
`: <注記>; ` に置く（HEAD を取れなかった worktree は `: HEAD を取れなかったので戻し方なし` だけ）。戻らないものは ignore されたファイルの件数とパス（先頭 20 件）と、
`down --volumes` で消える volume の名前（名前付き volume の無い project には付けず、引けなかった回は「名前を引けなかった」と書く）、Orca の worktree なら Orca のカード、
孤児の down ならコンテナと匿名 volume。何か止めたか消した回だけ、種類ごとの件数を通知 1 本で知らせる（`DRY_RUN=1` では書かない）。
直近は zsh の別名 `cleanup-ledger` で表にして見る。消す前の compose の stop は、直後の down でコンテナごと消えて
戻し方が打てないので書かない。ただし削除が拒否され、動かし直す `docker start` も失敗した回は、止めたままになるので
`compose-stop`（戻し方は `docker start <ID…>`）を書く。`git worktree remove` が中身を消す途中で失敗して登録だけ外れた回は、
`worktree-remove-failed`（戻し方は残ったフォルダを退けてからの `git worktree add`）を書く。
消したものについて聞かれたセッションの手順は `agents/claude/rules/cleanup-complaints.md`。

コンテナ側で落とすのは次の 2 種類だけ（削除を拒否された worktree の環境は壊さない）。

- 削除できた worktree のプロジェクト: `com.docker.compose.project.working_dir` ラベルで突き合わせ、
  名前を問わず `down --volumes` で名前付きボリュームごと消す。
- working_dir が既に消えている孤児: どこの worktree か分からないので、`$PROJECT_PREFIXES`
  のどれかで始まる名前か Orca 配下の working_dir のものだけ。ボリュームは残す。

共有インフラ（mysql、traefik、grafana…）や他リポジトリ、本体は
working_dir が健在なので触らない。判定は `tests/worktree-gc.sh` で CI が見張る。

ディスク回収は dangling image / volume と 168 時間より古い build cache のみ。
`docker image prune -a` を毎日回すとベースイメージが消えて build のたびに
再 pull になるため使わない。

手で確認・実行する場合:

```bash
DRY_RUN=1 ~/www/personal/dotfiles/home/scripts/worktree-gc.sh   # 消さずに判定だけ出す
tail -50 ~/Library/Logs/worktree-gc.log                # 直近の実行ログ
launchctl kickstart -k gui/$(id -u)/org.nix-community.home.worktree-gc  # 即時実行
```

閾値や除外を変えるだけなら `darwin-rebuild` は不要（LaunchAgent は `origin/main` のスクリプトを動かすので、
マージすれば次の実行から効く）。実行時刻を変えるときだけ `launch-agents.nix` を直して rebuild する。

## PR の自動対応と issue のキュー

`home/scripts/pr-dispatch.sh`（3 分ごと）は、自分の PR の保守（conflict・CI 失敗・未対応のレビュー）に加えて、
**キュー**を回す。キューは「自分がラベルを付けた自分の issue」で、ラベルを付けた時点の内容への承認として扱う。
ループは ready な issue に worktree を作って `/issue-worker <N> --approved-at <T>` を起動し、起動できたらラベルを外す。
worker は着手の直前に `pr-dispatch.sh check <N> <T>` で、その時点から内容が変わっていないことを確かめ、draft PR で終わる。
ready にするのは人。キューへの供給は `/issue-queue plan` と `/issue-queue groom`。

設定は `~/Library/Application Support/pr-dispatch/config`（追跡しない。`key=value` を 1 行ずつ。同じキーは後の行が勝つ）。

| キー | 中身 | 無いとき |
|---|---|---|
| `queue_repos` | キューの対象のリポ（`owner/repo` をカンマ区切り）。主 checkout を Orca に登録しておく | キューは無効 |
| `queue_label` | キューのラベルの名前 | キューは無効 |
| `max_wip` | キュー由来の worktree のうち、open の PR が無い・エージェントが動いている・Needs decision のものの数の線（作成の結果待ちも数える） | 4 |
| `max_per_day` | 1 日（JST）に作る worktree の数の線 | 2 |
| `max_open_prs` | 自分の open PR 全部（draft・古いものを含む）の数の線 | 0（キューは何も起動しない） |
| `max_worktrees` | Orca の worktree（主 checkout 以外）の数の線。PR の取り込みと共通 | 0（作らない） |
| `ask_title_words` / `ask_labels` | 題名に入る語・付いたラベル（カンマ区切り）で、ラベルがあっても起動しない issue | 語は `DEFAULT_TITLE_WORDS`、ラベルは無し |
| `adopt_prs` | `true` で、Orca に登録したリポの worktree の無い PR にも、対応が要るときに worktree を作る | 作らない |

線はどれも「新しい着手を止める線」で、厳密な上限ではない。対象外の issue と理由は
`DRY_RUN=1 VERBOSE=1 ~/www/personal/dotfiles/home/scripts/pr-dispatch.sh` で出る。

止め方:

- **新しい着手だけ止める**: `queue_repos` を空にする（行を消す）。動いている worker と、その PR の保守・ボードは続く。
- **起動を全部止める**: `~/Library/Application Support/pr-dispatch/BRAKE` を置く（空でよい）。再開・PR の保守・キューの起動が止まり、ボードの更新は続く。
- 1 件だけ止める: その issue のラベルを外す。起動済みのものは、worker のタブを閉じる。失敗した issue をやり直させるのは、ラベルの付け直し（古い worktree を消してから）。

## 放置セッションの検出と停止

`home/launch-agents.nix` の LaunchAgent が 10 分ごとに `home/scripts/agent-gc.sh scan --auto` を回す。巡回は worktree-gc と同じく
origin/main の写しを動かす（`home/run-from-main.nix`。手で打つ `agent-gc` は checkout のまま）。
idle が 24 時間（memory pressure が WARN 以上なら 12 時間）を超え、Orca でも done のまま放置された
Claude / Codex のセッションを見つけると通知する。pr-dispatch が自動で起動したセッションは、指示のまま終わって 10 分で候補になる（人が続きを打ったもの・最後の発言が質問か取れないものは普通の閾値）。巡回が止めるのは、規則 `session_autostop` を有効にしたときだけ（下）。設計は `docs/agent-gc-design.md`。

```sh
agent-gc list                  # 候補と、残した理由を一覧にする
agent-gc stop --listed         # list で見せた候補に /exit を送る（KILL はしない）
agent-gc stop <pid>...         # 指定した pid だけ止める
DRY_RUN=1 agent-gc stop --listed  # 送らずに対象だけ出す
tail -50 ~/Library/Logs/agent-gc.log
```

入力欄に書きかけがあるもの、Orca の端末が分からないもの、cwd が分からないもの、cwd が「触らない」リスト（上の `~/.config/cleanup-keep`）か
`EXCLUDE_RE` に当たるものは止めない。Orca で Needs decision のカードは、idle が `DECISION_IDLE_H`（既定 168 時間）を超えるまで止めない。裏で動くものも止めない: 子孫にシェルが居るもの（`bg-shell`。裏の Bash コマンド）と、
会話記録に予約を作る呼び出し（`CronCreate`・`ScheduleWakeup`）か `/clear` で引き継いだ予約（`session_cron_carry`）が在る Claude（`scheduled`。済んだ予約でも残る。
会話記録が引けなければ `sched-unknown`）。止めたいときは、そのタブで `/exit` を打つ。入力欄と記録は、送る直前に確かめ直す。リストは cwd が行そのものか行の下のときだけ当たる（worktree-gc と違い、行が cwd の中を指しても守らない）。
**リストが無い・読めない回の `stop` は 1 本も止めず**、通知を 1 日 1 回出す。
止めたセッションは、残ったタブに表示される `claude --resume <id>` / `codex resume <id>` で戻れる。タブを閉じた後は、
台帳（zsh の別名 `cleanup-ledger`）の戻し方を打つ。起動時の引数のうち `--plugin-dir`・`--model`・`--effort` だけを `--resume` の前に付ける
（位置引数の指示や `--prefill` は、再開のときに次のターンとして実行されるので付けない）。Codex は ID を残さず `codex resume` の一覧から選ぶ。
`/exit` を送っても待ち時間のうちに終わらなかったものも、規則に `(/exit 送信済み・終了は未確認)` を付けて台帳に残す。
Claude の行の「戻らないもの」には、`--resume` で戻らない裏のコマンド・モニター・自分で間隔を決める `/loop` を書く（在ったかは分からない）。

巡回の中で止めるのは、`~/.config/worktree-gc.env` の `RULE_session_autostop=off|list|on`（上の規則のスイッチと同じ。無ければ環境変数、未設定は off）。
`list` は何も送らず、止める予定を台帳に `plan-session` で書く（候補の通知は今どおり）。`on` は `agent-gc stop --listed` と同じ確かめ方で `/exit` を送り、
止めた回に「放置セッション <n> 本を止めた」の通知を 1 本出す（候補の通知は出さない）。`on` は同じプロセスに 2 度送らず（`autostop-sent.tsv`）、台帳に書けない回は 1 本も止めない。
`CLEANUP_KEEP` を変えるなら、両方のジョブに同じ値が渡るようにする（`worktree-gc.env` だけで変えると、自動停止は動かない。ログに WARN）。
送る・台帳に書くのは LaunchAgent の `scan --auto` だけで、手で打つ `agent-gc scan` と `DRY_RUN=1` は `would stop` を出すだけ。
有効にするときは、まず `list` で 1 日置いて `plan-session` の行を見る。止めてほしくないもの（予約タスクを持つセッションなど）は「触らない」リストに cwd を足す。
`on` にした最初の巡回で、候補の全部が続けて止まる。やめるときは行を消すか `off` にする（rebuild 不要）。

## コンテナの異常終了の記録

Docker はコンテナを起動し直すたびに終了コードと OOMKilled を戻すので、restart policy で戻ったコンテナは後から
`docker inspect` しても落ちた理由が分からない。VM のカーネルログもメモリ不足 1 回分で上書きされる。
`home/launch-agents.nix` の LaunchAgent が `home/scripts/container-events.sh` を常駐させ、`docker events` の
die / oom を落ちたその場で記録する。

対象のコンテナは公開リポに置かず、手元の `~/.config/container-events.env` に書く（無ければ何も記録しない）:

```bash
CONTAINERS="name1 name2"   # 対象のコンテナ名（空白区切り、完全一致）
KERNEL_LOG_IMAGE=alpine:3  # カーネルログを取る使い捨てコンテナのイメージ（既定 alpine:3。ローカルに無ければ取らずに諦める）
KERNEL_LOG_INTERVAL=60     # 前の採取からこの秒数の内側の 137 では採取を省く（既定 60）
```

記録は `~/Library/Application Support/container-events/events.tsv` にタブ区切りで 1 行 1 件（時刻 UTC・コンテナ名・イベント・
終了コード・補足。空の欄は `-`）。イベントは `die`・`oom` と、`die` が 137 のときにその場で `dmesg` から取ったメモリ不足の行
（`kernel`）、記録していた区間の始まりと終わり（`stream-start`・`stream-end`）。`stream-end` から次の `stream-start` までの
イベントは取れていない。`stream-end` を挟まずに `stream-start` が続いたら、前の区間は KILL・電源断などで終わりが記録されていない。
Docker に繋がらない間は記録に書かずに終わり、60 秒おきに起動し直す。対象のコンテナが未設定なら起動し直さない。

人の `down` や Docker の更新も `die` を出すので、メモリ不足の疑いとして数えるのは終了コード 137 だけ:

```bash
awk -F'\t' '$3 == "die" && $4 == "137" { n++ } END { print n + 0 }' "$HOME/Library/Application Support/container-events/events.tsv"
```

137 は `docker stop` の待ち切れ（SIGKILL）でも出る。メモリ不足かは直後の `kernel` の行で確かめる。`kernel` の行はその採取で
新しく見つかったメモリ不足の行だけ（前の採取で記録した行は書かない）なので、行の中のプロセス名・コンテナの ID が落ちたコンテナの
ものかを見る。前の採取から 60 秒以内の 137 では採取を省き、省いた間の行は次の採取で新しい行として拾う（それまでにバッファから
流れていれば拾えない）。初回の採取では、バッファに残っている過去のメモリ不足の行がまとめて書かれる。

```bash
tail -50 ~/Library/Logs/container-events.log
launchctl kickstart -k gui/$(id -u)/org.nix-community.home.container-events  # 設定やスクリプトの変更を効かせる
```

常駐するので、設定を書いた・書き換えたときと、スクリプトの変更をマージしたときは `kickstart -k` で起動し直す
（未設定で終わったジョブは起動し直さず、動いているジョブは次に切れるまで前の版で動く）。
このジョブを足す変更はマージしてから rebuild する（先に rebuild すると、スクリプトがまだ無く 60 秒おきに失敗がログに積まれる）。

## auto memory の自動整理

Claude Code の auto memory（`~/.claude/projects/<p>/memory/`）と、全リポ共通の共有メモリ
（`~/.claude-shared-memory/`、`agents/claude/CLAUDE.md` が `@import` する）を、`home/launch-agents.nix`
の LaunchAgent が毎日 04:30 に `home/scripts/memory-maintenance.sh` で整理する。設計と判断の経緯は
`docs/memory-maintenance-design.md`。

- LaunchAgent が動かすのは `origin/main` から取り出したスクリプトの写し（`home/run-from-main.nix`）。
  手元の checkout のブランチには左右されず、スクリプトの変更はマージすれば次の実行から効く。下の手動実行は作業ツリーのスクリプトを動かす。
- 各 memory dir を git で snapshot し、前回以降に変わったファイルだけを `claude -p --restricted` に整理させる。
  変化が無ければ AI は起動しない。AI ができるのは作業領域の読み取りと、memory の写しの編集だけ。
- 自動で行うのは、説明の短縮・重複の統合・根拠のある事実の更新・根拠のある陳腐化の削除・共有への移動。
  feedback 型は単独では消さない。保守の間に対話セッションが書き換えたファイルは写さず翌日に回す。
- グローバル（dotfiles）やリポの rules への昇格は、1 日 5 件まで 1 件ずつ PR にする（Orca に worktree を作るので、
  その後の CI・レビュー対応は pr-dispatch が行う）。dotfiles は公開リポなので、push の前に社内情報を検査する。
- PR がマージされて昇格先に見えたら、元のメモリを縮小・削除し、`[[name]]` のリンクを書き換える。
- 全件の見直しが 28 日以上前の dir を、1 日 1 つ全件見直す。

```bash
DRY_RUN=1 ~/www/personal/dotfiles/home/scripts/memory-maintenance.sh    # 何も書かず、対象と lint だけ出す
~/www/personal/dotfiles/home/scripts/memory-maintenance.sh full <p> [--seed <file>]  # 1 つの dir を今すぐ全件見直す
tail -50 ~/Library/Logs/memory-maintenance.log
launchctl kickstart -k gui/$(id -u)/org.nix-community.home.memory-maintenance   # 即時実行
```

状態は `~/Library/Application Support/memory-maintenance/`（`cursor/`、`full-done/`、`proposals/<id>.json`、
`runs/`、`needs-human.md`）。

戻し方:

- 保守の変更は memory dir ごとに `maintenance: ...` のコミットになっている。
  `git -C <memory dir> log --oneline` で探し、`git -C <memory dir> revert --no-edit <sha>` で戻す。
- 共有への移動は、共有側と元の dir の 2 つのコミットになっている。元側だけ戻すと重複が残るだけで、内容は失われない。
- 提案を取り下げるには `proposals/<id>.json` を消す。

## シークレットと移行対象外データ

次のデータはコミットしない。

- API token、PAT、秘密鍵、`.env*`
- GitHub CLIやGoogle Cloud SDKの認証情報
- SSH / GPG秘密鍵
- Herd、Docker、ブラウザ、各GUIアプリのユーザーデータ

これらはKeychain、1Password、Time Machine、各サービスへの再ログインで移行する。
