{
  description = "wadakatu's macOS system flake";

  # inputs: この flake が依存する外部リソース。
  # flakehub URL は Determinate Systems が提供する SemVer ピン留め対応の参照方法。
  # 公式の Determinate 連携ガイド (https://docs.determinate.systems/guides/nix-darwin/) に準拠。
  inputs = {
    # Determinate Nix の nix-darwin 連携モジュール。これを使うと nix-darwin 側の
    # Nix 管理（services.nix-daemon 等）が無効化され、Determinate がインストールした
    # Nix デーモンと衝突しなくなる。
    determinate.url = "https://flakehub.com/f/DeterminateSystems/determinate/3";

    # nixpkgs: ほぼ全てのパッケージが含まれる本体。
    nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0";

    # 安定版 (0 = nixos-26.05) に新しい版が無いパッケージだけをここから取る。
    # 0.1 は nixos-unstable を指す。
    nixpkgs-unstable.url = "https://flakehub.com/f/NixOS/nixpkgs/0.1";

    # nix-darwin: macOS をシステムレベルで宣言的に管理するための仕組み。
    nix-darwin = {
      url = "https://flakehub.com/f/nix-darwin/nix-darwin/0";
      # 同じ nixpkgs を共有させ、ストア肥大化と挙動の食い違いを防ぐ。
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # home-manager: ユーザー領域 (~/) のドットファイル・パッケージ・サービスを
    # 宣言的に管理。nix-darwin の中にモジュールとして組み込んで使う。
    home-manager = {
      url = "https://flakehub.com/f/nix-community/home-manager/0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nix-darwin, nixpkgs, nixpkgs-unstable, determinate, home-manager }:
    let
      # Apple Silicon。Intel Mac なら "x86_64-darwin"。
      system = "aarch64-darwin";
      pkgsUnstable = nixpkgs-unstable.legacyPackages.${system};

      # キーが .#<name> と rebuild の設定名。パスはホームからの相対指定。
      hosts = {
        work = {
          username = "wadakatu";
          dotfilesPath = "www/personal/dotfiles";
          # 夜間に自動処理を動かすので、充電器につないでいる間はスリープさせない。
          extraModules = [ ./system/power.nix ];
        };
        personal = {
          username = "koyoisono";
          dotfilesPath = "Documents/Programming/dotfiles";
        };
      };

      mkDarwin = name: { username, dotfilesPath, extraModules ? [ ] }:
        let
          homeDirectory = "/Users/${username}";
          dotfilesDir = "${homeDirectory}/${dotfilesPath}";
        in
        nix-darwin.lib.darwinSystem {
          specialArgs = { inherit homeDirectory; };
          modules = [
            determinate.darwinModules.default
            home-manager.darwinModules.home-manager
            (import ./modules/home-manager-docs.nix { revision = nixpkgs.rev; })
            ./modules/homebrew.nix
            ./modules/codex.nix
            ./system/defaults.nix
            {
              nixpkgs.hostPlatform = system;
              system.configurationRevision = self.rev or self.dirtyRev or null;
              system.stateVersion = 6;

              # /etc/nix/nix.custom.conf の管理を引き継ぐ。初回の退避手順は README 参照。
              determinateNix = {
                enable = true;
                customSettings = { };
              };

              # Homebrew の適用先。Home Manager もこのユーザー宣言から名前とホームを取得する。
              system.primaryUser = username;
              users.users.${username}.home = homeDirectory;
              home-manager = {
                useGlobalPkgs = true;
                useUserPackages = true;
                backupFileExtension = "before-hm";
                extraSpecialArgs = {
                  inherit dotfilesDir pkgsUnstable;
                  darwinConfigName = name;
                };
                users.${username} = ./home/default.nix;
              };
            }
          ] ++ extraModules;
        };

      darwinConfigurations = builtins.mapAttrs mkDarwin hosts;
    in
    {
      inherit darwinConfigurations;
      checks.${system} = nixpkgs.lib.mapAttrs' (name: darwin:
        nixpkgs.lib.nameValuePair "darwin-${name}" darwin.system
      ) darwinConfigurations // {
        static = import ./tests/static.nix {
          pkgs = nixpkgs.legacyPackages.${system};
          src = self.outPath;
        };
        mise-trust = import ./tests/mise-trust.nix {
          pkgs = nixpkgs.legacyPackages.${system};
          mise = pkgsUnstable.mise;
        };
      };
    };
}
