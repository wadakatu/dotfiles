# Home Manager 26.05 のマニュアル生成時だけ、Nixpkgs 由来の宣言をソースへのリンクにする。
# https://github.com/nix-community/home-manager/pull/8942 を含む版に更新したら外す。
{ revision }:
{ lib, ... }:
{
  nixpkgs.overlays = [
    (_: prev:
      let
        prefix = "${toString prev.path}/";
        link = decl:
          if !builtins.isAttrs decl && lib.hasPrefix prefix (toString decl) then
            let file = lib.removePrefix prefix (toString decl);
            in {
              name = "<nixpkgs/${file}>";
              url = "https://github.com/NixOS/nixpkgs/blob/${revision}/${file}";
            }
          else decl;
      in {
        nixosOptionsDoc = args:
          if (args.variablelistId or null) != "home-manager-options" then
            prev.nixosOptionsDoc args
          else
            prev.nixosOptionsDoc (args // {
              transformOptions = opt:
                let doc = args.transformOptions opt;
                in doc // { declarations = map link doc.declarations; };
            });
      })
  ];
}
