{ config, pkgs, dotfilesDir, ... }: {
  # AI ツールのログ・キャッシュ・worktree を Time Machine から外し続ける LaunchAgent。
  # 除外は消えて作り直されると外れるので、15 分ごとに探し直して付け直す (home/scripts/tm-exclude.sh)。
  # worktree を探す場所はマシンごとに ~/.config/tm-exclude.env の ROOTS で渡す。
  launchd.agents.tm-exclude = {
    enable = true;
    config = {
      # origin/main から取り出したスクリプトの写しを動かす (worktree-gc.nix と同じ)。
      ProgramArguments = [ "${import ./run-from-main.nix { inherit pkgs dotfilesDir; } "tm-exclude"}" ];
      RunAtLoad = true;
      # WatchPaths は監視パスの直下しか見ず、深い所にできる worktree を拾えないので間隔実行にする。
      StartInterval = 900;
      StandardOutPath = "${config.home.homeDirectory}/Library/Logs/tm-exclude.log";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/tm-exclude.log";

      EnvironmentVariables = {
        PATH = "/etc/profiles/per-user/${config.home.username}/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
      };
    };
  };
}
