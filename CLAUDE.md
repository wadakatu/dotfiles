# CLAUDE.md

macOS の環境を **nix-darwin + home-manager + Nix flakes** で宣言的に管理するリポジトリ（Nix 移行は 2026 年 5 月に完了）。
構成とセットアップ手順は `README.md`、新 Mac 移行の判断状況は `docs/migration-audit.md` が正。

## このプロジェクトの目的

新しい Mac でも、`flake.nix` の `darwinConfigurations`（今は `work` と `personal`）を 1 回適用するだけで同じ環境（CLI ツール、GUI アプリ、シェル設定、macOS システム設定）が再現される状態を保つ。初回の適用手順は `README.md` の「新しい Mac の初回セットアップ」。

- バージョンを `flake.lock` で完全固定し、3年後でも同じ環境を立ち上げられること
- 環境構築を宣言的に記述し、ロールバック可能にすること

## 作業の決まり

- `darwin-rebuild switch` のような副作用のあるコマンドは、ユーザーが自分のターミナルで実行できるよう提示する（sudo が要るものは `! <command>` だとパスワードを読めず失敗する）
- Nix の API、オプション名、モジュール構成、慣習で不確かな点は、次のいずれかで確かめてから書く。誤ったオプション名や型は静的にも実行時にも検出されにくく、後で原因の分からないエラーになるため：
  - 公式マニュアル（[nix-darwin](https://nix-darwin.github.io/nix-darwin/manual/) / [home-manager](https://nix-community.github.io/home-manager/) / [Nixpkgs](https://nixos.org/manual/nixpkgs/stable/) / [Nix](https://nix.dev/manual/nix/)）
  - `nix-darwin` / `home-manager` の options 検索（`darwin-rebuild manpage` や [search.nixos.org](https://search.nixos.org/)）
  - 直近のコミュニティのベストプラクティス（[nix.dev](https://nix.dev/) や Discourse の最近のスレッド）

## 移行の経緯

移行前の構成と Phase ごとの方針（Nix ファイルのコメントの「Phase N」）は `docs/nix-migration-history.md` に移した。

## 技術的な決定事項

- **flakes は必須**。`nix.settings.experimental-features = [ "nix-command" "flakes" ];`
- **GUI アプリは Homebrew cask のまま**。nix-darwin の `homebrew.casks` 経由で宣言する
- **シークレット / 個人情報**（メールアドレス、SSH 鍵など）はリポジトリにコミットしない。`.gitconfig` の `user.email` などは `home.file` の代わりに別途管理する設計を検討
- **言語ランタイム**はPHP / ComposerをHerd、それ以外のグローバルランタイムをmiseで管理する。PythonはCodex・Claudeの汎用処理向けにmiseの`latest`（プレリリースを除く最新安定版）を使い、プロジェクト固有の設定を優先する。特定プロジェクトでは`direnv + nix develop` / `devenv`との共存も可能
- **Herd 注入の `HERD_PHP_XX_INI_SCAN_DIR`** は `home/zsh.nix` の `initContent` にハードコード。PHP バージョン追加時は Nix ファイルを更新する運用
- **Nix インストーラ**: [Determinate Nix Installer](https://github.com/DeterminateSystems/nix-installer) を採用。flakes デフォルト有効、クリーンなアンインストール可能
- **flake input URL**: Determinate 連携ガイドに合わせて flakehub.com URL を採用（SemVer ピン留め対応）
- **darwinConfiguration の名前**: ホスト名ではなく用途の論理名（`work` / `personal`）を使う。同じ用途の新しい Mac でも `.#work` / `.#personal` で同じ設定を呼べる
- **Determinate モジュール採用**: `determinate.darwinModules.default` + `determinateNix.enable = true` を flake に組み込み、nix-darwin の Nix 管理（`nix.settings.*` 等）は無効化。これらのオプションは書いても無視されるため記述しない

## ハマりポイントの参考リンク

- [nix-darwin manual](https://nix-darwin.github.io/nix-darwin/manual/)
- [home-manager manual](https://nix-community.github.io/home-manager/)
- [Davis Haupt: Managing dotfiles on macOS with Nix](https://davi.sh/blog/2024/02/nix-home-manager/)
- [Nix on MacOS - The Good, the Bad and the Ugly](https://drakerossman.com/blog/nix-on-macos-the-good-the-bad-and-the-ugly)

## ハマりポイント (運用時メモ)

- **`darwin-rebuild switch` 後にコマンドが見つからない**: `/etc/zshenv` のガードフラグ `__NIX_DARWIN_SET_ENVIRONMENT_DONE` のせい。`exec zsh` でも PATH 再構築されない。ターミナル丸ごと開き直すか、ガードフラグを unset してから `exec zsh`
- **nix-darwin が `Unexpected files in /etc` で失敗**: 該当ファイルを `.before-nix-darwin` リネームで通る (Issue #1298)
- **home-manager の `backupFileExtension` が symlink には効かない**: 既存 symlink は手で削除する必要あり (`check-link-targets.sh` 39行目の `! -L` 条件)
- **flake.nix を git add してないと Nix から見えない**: 「ファイルが存在しない」エラーで分かりにくい。新規 .nix ファイルは必ず `git add`

## Claude 向けの作業時チェックリスト

- [ ] flake.nix を編集したら `nix flake check` の実行をユーザーに提案
- [ ] nix-darwin 設定を変えたら `darwin-rebuild build --flake .#<設定名>` で dry-run を先に提案
