{ config, pkgs, ... }:
let
  # nixpkgs の mise は nixos-unstable でも 2026.12.2 より前で、TLS 1.2 までしか話せない。署名検証で使う
  # sigstore のサーバーは TLS 1.3 を必須にしたので、検証つきの mise install が失敗する
  # (https://github.com/jdx/mise/issues/16409)。
  # nixpkgs の mise が 2026.12.2 以降になったら消して、nixpkgs のものに戻す。
  mise = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "mise";
    version = "2026.12.23";
    src = pkgs.fetchurl {
      url = "https://github.com/jdx/mise/releases/download/v${finalAttrs.version}/mise-v${finalAttrs.version}-macos-arm64.tar.gz";
      hash = "sha256-XINcDz5XBQgZgatOYOtTp9/poWyStj8xCa81wQtUzK8=";
    };
    installPhase = ''
      runHook preInstall
      install -Dm755 bin/mise "$out/bin/mise"
      install -Dm644 man/man1/mise.1 "$out/share/man/man1/mise.1"
      mkdir -p "$out/share/zsh/site-functions"
      HOME="$TMPDIR" "$out/bin/mise" completion zsh > "$out/share/zsh/site-functions/_mise"
      runHook postInstall
    '';
    meta.mainProgram = "mise";
  });
in
{
  # 言語ランタイムは現環境に合わせて mise に一本化する。
  # 原則は移行時点のバージョンを固定する。PythonはCodex・Claudeの汎用処理向けに
  # 最新安定版を使い、プロジェクト固有の設定がある場合はそちらを優先する。
  programs.mise = {
    enable = true;
    package = mise;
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
      settings.trusted_config_paths = [ "${config.home.homeDirectory}/orca/workspaces" ];
    };
  };
}
