# Nix 移行の記録

2026年5月に完了した Nix 移行の、移行前の構成と Phase ごとの方針。`flake.nix` などのコメントにある「Phase N」はここを指す。現在の構成は `README.md` が正。

## 現状（移行前）

```
.
├── Brewfile        # CLI + cask 一覧
├── brew.sh         # brew bundle 実行スクリプト
├── init.sh         # Rosetta → symlink → brew の順で実行
├── symlink.sh      # zsh/git/vim を ~/.config 配下へシンボリックリンク
├── git/            # .gitconfig, .gitignore_global
├── iterm/          # iTerm2 プロファイル (wadakatu.json)
├── vim/            # .vimrc
└── zsh/            # .zshenv, .zshrc, aliases.zsh, paths.zsh, plugins.zsh, prompts.zsh, .fzf.zsh
```

セットアップ手順: `git clone` → `sh init.sh`。

## 目標構成（移行後）

```
.
├── flake.nix              # エントリポイント、inputs (nixpkgs, nix-darwin, home-manager) を定義
├── flake.lock             # バージョン固定
├── hosts/
│   └── mymac/             # ホスト別 nix-darwin 設定
│       └── default.nix
├── home/
│   ├── default.nix        # home-manager のエントリ
│   ├── zsh.nix            # programs.zsh.* に移行
│   ├── git.nix            # programs.git.* に移行
│   ├── vim.nix            # programs.vim.* に移行
│   └── packages.nix       # CLI ツール (環境変数 PATH に出るもの)
├── modules/
│   └── homebrew.nix       # nix-darwin の homebrew.casks (GUI アプリは brew のまま)
├── system/
│   └── defaults.nix       # macOS の defaults write 系を宣言化
└── iterm/wadakatu.json    # iTerm2 プロファイルは移行対象外（後述）
```

## 移行方針（Phase 単位）

各 Phase が独立して動作する状態を保ち、途中で頓挫しても現状に戻せるようにする。

### Phase 1: Nix 本体と最小 flake のセットアップ
- Determinate Nix Installer で Nix をインストール
- flake.nix の雛形を置き、`nix flake check` が通る状態にする
- この時点では既存の Brewfile / symlink.sh はそのまま動く

### Phase 2: home-manager で zsh / git / vim を宣言化
- `programs.zsh`, `programs.git`, `programs.vim` モジュールに段階的に書き換える
- ファイルの中身は `home.file` で参照する手もあるが、学習目的なので Nix のモジュールに置き換える方を優先
- 各設定を移行するたびに新シェルを立ち上げて挙動を確認

### Phase 3: Brewfile を nix-darwin に統合
- CLI ツール (`gcc`, `webp`, zsh プラグイン群) は **nixpkgs** に移す
- GUI cask (`phpstorm`, `chrome`, `slack` など自動更新するもの) は **`homebrew.casks`** として nix-darwin 経由で brew に残す
  - **理由**: Nix は GUI アプリの自動更新と相性が悪く、Spotlight 連携も弱いため
- `Brewfile` をリポジトリから消すのは Phase 5 で

### Phase 4: macOS システム設定の宣言化
- `system.defaults.dock`, `system.defaults.finder`, `system.defaults.NSGlobalDomain` など
- nix-darwin がカバーしていない設定は `system.activationScripts` で `defaults write` を呼ぶ

### Phase 5: レガシースクリプトの撤去と README 刷新
- `init.sh` / `symlink.sh` / `brew.sh` / `Brewfile` を削除（git history には残る）
- README に新しいセットアップ手順を書く
