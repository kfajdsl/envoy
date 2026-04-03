{
  description = "An empty flake template that you can adapt to your own environment";

  inputs = {
    nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0.1";
  };

  outputs =
    { nixpkgs, ... }:
    let
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      forEachSupportedSystem =
        f:
        nixpkgs.lib.genAttrs supportedSystems (
          system:
          f {
            inherit system;
            pkgs = import nixpkgs {
              inherit system;
              config.allowUnfree = true;
            };
          }
        );
    in
    {
      devShells = forEachSupportedSystem (
        { pkgs, ... }:
        let
          luaVersion = "5.5.0";
          luaSrc = pkgs.fetchzip {
            url = "https://www.lua.org/ftp/lua-${luaVersion}.tar.gz";
            hash = "sha256-0hEjDzvMqWZaLLeDjjTH7SP8XDdObgZ+UydGr6/d46o=";
          };

          libxevRev = "d398cba9bf711fa4dd21c48bf73d25e4d8986408";
          libxevSrc = pkgs.fetchFromGitHub {
            owner = "mitchellh";
            repo = "libxev";
            rev = libxevRev;
            hash = "sha256-unPr1VwzHUaScXn4fDBXrfgN10ngaE0A8FTXWvKrgVE=";
          };

          eldev = pkgs.stdenvNoCC.mkDerivation {
            pname = "eldev";
            version = "1.11";
            src = pkgs.fetchurl {
              url = "https://raw.githubusercontent.com/emacs-eldev/eldev/259b7dc9e611028c00d3ac9d736dcedc65978cd5/bin/eldev";
              hash = "sha256-NETAD15zNPf+skY4SNvCIW0PQRmPmyB/bMmufQfuaq8=";
            };
            dontUnpack = true;
            dontBuild = true;
            installPhase = ''
              mkdir -p $out/bin
              cp $src $out/bin/eldev
              chmod +x $out/bin/eldev
            '';
          };
        in
        {
          default = pkgs.mkShell {
            packages = with pkgs; [
              eldev
              nixfmt
              zig
              zls
            ];

            env = { };

            shellHook = ''
              ln -sfn ${luaSrc} lua-${luaVersion}
              ln -sfn ${libxevSrc} libxev
            '';
          };
        }
      );

      formatter = forEachSupportedSystem ({ pkgs, ... }: pkgs.nixfmt);
    };
}
