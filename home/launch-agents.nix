{ config, pkgs, dotfilesDir, ... }:
let
  inherit (config.home) username homeDirectory;
  launcher = import ./run-from-main.nix { inherit pkgs dotfilesDir; };

  # キーは LaunchAgent 名、home/scripts/<名前>.sh、ログ名で共通。
  # 無人実行は必ず origin/main の写しを経由する。起動条件は launchd の設定をそのまま書く。
  jobs = {
    worktree-gc.schedule.StartCalendarInterval = [ { Minute = 0; } ];

    # 再起動後のセッション再開を先に処理し、同じ worktree への PR 対応と重ねない。
    # 子の agent-resume も終了させるため AbandonProcessGroup は既定の false のまま。
    pr-dispatch.schedule = {
      RunAtLoad = true;
      StartInterval = 180;
    };

    agent-gc = {
      # --auto のある巡回だけが自動停止と台帳への記録を行う。
      args = [ "scan" "--auto" ];
      schedule.StartInterval = 600;
    };

    container-events.schedule = {
      # Docker の切断時だけ再起動。監視対象が未設定なら正常終了する。
      KeepAlive.SuccessfulExit = false;
      ThrottleInterval = 60;
    };

    memory-maintenance = {
      schedule.StartCalendarInterval = [ { Hour = 4; Minute = 30; } ];
      extraPath = [ "${homeDirectory}/.local/bin" ]; # claude
      env.DOTFILES_DIR = dotfilesDir;
    };

    # WatchPaths では深い階層の worktree を拾えないので定期的に探し直す。
    tm-exclude.schedule = {
      RunAtLoad = true;
      StartInterval = 900;
    };
  };

  mkAgent = name: { schedule, args ? [ ], extraPath ? [ ], env ? { } }:
    let
      log = "${homeDirectory}/Library/Logs/${name}.log";
      # launchd の既定 PATH では Nix の git や docker を解決できない。
      path = [ "/etc/profiles/per-user/${username}/bin" ] ++ extraPath
        ++ [ "/usr/local/bin" "/usr/bin" "/bin" "/usr/sbin" "/sbin" ];
    in
    {
      enable = true;
      config = schedule // {
        ProgramArguments = [ "${launcher name}" ] ++ args;
        StandardOutPath = log;
        StandardErrorPath = log;
        EnvironmentVariables = env // { PATH = builtins.concatStringsSep ":" path; };
      };
    };
in
{
  launchd.agents = builtins.mapAttrs mkAgent jobs;

  # 手動の list / stop は checkout を使う。自動巡回用の --auto は渡さない。
  home.file.".local/bin/agent-gc".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfilesDir}/home/scripts/agent-gc.sh";
}
