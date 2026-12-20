{ config, lib, pkgsUnstable, ... }:
let
  # Claude Code の一時ディレクトリ (macOS は /tmp/claude-<uid>。scratchpad もこの下) を指す symlink。
  # uid は評価時に分からないので activation で張り、mise が設定値の symlink を解決して比べるのに任せる。
  # https://code.claude.com/docs/en/env-vars (CLAUDE_CODE_TMPDIR)
  claudeTmpLink = "${config.home.homeDirectory}/.local/state/claude-tmp";
in
{
  home.activation.claudeTmpLink = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run mkdir -p ${lib.escapeShellArg (dirOf claudeTmpLink)}
    run ln -sfn "/tmp/claude-$(id -u)" ${lib.escapeShellArg claudeTmpLink}
  '';

  # 言語ランタイムは現環境に合わせて mise に一本化する。
  # 原則は移行時点のバージョンを固定する。PythonはCodex・Claudeの汎用処理向けに
  # 最新安定版を使い、プロジェクト固有の設定がある場合はそちらを優先する。
  programs.mise = {
    enable = true;
    # 安定版 26.05 の mise (2026.5.12) は、使っているリポジトリの mise.toml の min_version
    # (2026.9.16) を満たさないので unstable から取る。
    # nixpkgs が 26.11 (2026-11 末リリース予定) に上がったら外す。
    package = pkgsUnstable.mise;
    enableZshIntegration = true;

    globalConfig = {
      tools = {
        bun = "1.1.38";
        node = "23.4.0";
        pnpm = "9.15.0";
        python = "latest";
        yarn = "1.22.19";
      };

      settings.idiomatic_version_file_enable_tools = [ "node" ];
      # Orca が作る worktree はパスが毎回新しく、未 trust のままだと mise shim
      # 経由の node が失敗して Claude Code の hook（ponytail 等）がエラーになる。
      # scratchpad に作る worktree も同じ。mise は前置一致をパスの要素単位で比べ、両辺の symlink を解決する
      # (/tmp と /private/tmp のどちらでも通る)。tests/mise-trust.nix が使う版で確かめる。
      settings.trusted_config_paths = [
        "${config.home.homeDirectory}/orca/workspaces"
        claudeTmpLink
      ];
    };
  };
}
