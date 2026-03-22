{
  description = "An empty flake template that you can adapt to your own environment";

  inputs = {
    nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0.1"; 
  };

  # Flake outputs
  outputs =
    { self, ... }@inputs:
    let
      # The systems supported for this flake's outputs
      supportedHostSystems = [
        "x86_64-linux" # 64-bit Intel/AMD Linux
        "aarch64-linux" # 64-bit ARM Linux
        "aarch64-darwin" # 64-bit ARM macOS
      ];

      crossSystems = {
        aarch64-darwin = {
          config = "arm64-apple-darwin";
          xcodePlatform = "MacOSX";
          platform = { };
        };
        x86_64-linux-musl = {
          config = "x86_64-unknown-linux-musl";
        };
        aarch64-linux-musl = {
          config = "aarch64-unknown-linux-musl";
        };
      };

      # Helper for providing system-specific attributes
      forEachSupportedSystem =
        f:
        inputs.nixpkgs.lib.genAttrs supportedHostSystems (
          system:
          f rec {
            inherit system;
            pkgs = import inputs.nixpkgs {
              inherit system;
              config.allowUnfree = true;
            };

            # the actual build target platforms' nixpkgs
            crossPkgs =
              let
                inherit (pkgs) lib; 
              in
                (builtins.mapAttrs (s: crossSystem:
                  if s == system then
                    pkgs # if host is the same as target system, reuse pkgs
                  else
                    import inputs.nixpkgs {
                      inherit system;
                      config.allowUnfree = true;
                      inherit crossSystem;
                    }
                ) crossSystems);
          }
        );
    in
    {
      # Development environments output by this flake

      # To activate the default environment:
      # nix develop
      # Or if you use direnv:
      # direnv allow
      devShells = forEachSupportedSystem (
        { pkgs, system, crossPkgs }:
        let
          inherit (pkgs) lib;

          luaVersion = "5.5.0";
          luaSrc = pkgs.fetchzip {
            url = "https://www.lua.org/ftp/lua-${luaVersion}.tar.gz";
            hash = "sha256-0hEjDzvMqWZaLLeDjjTH7SP8XDdObgZ+UydGr6/d46o=";
          };

          mkDevShell = p: p.mkShell {
            packages = with p; [
              nixfmt
              zig
              zls
            ];

            # Set any environment variables for your development environment
            env = { };

            # Add any shell logic you want executed when the environment is activated
            shellHook = "
              ln -s ${luaSrc} ./lua-${luaVersion}
            ";
          };
        in
        {
          default = mkDevShell pkgs;

        } // lib.mapAttrs' (s: cpkgs:
          { value = mkDevShell cpkgs; name = "cross-${s}"; }
        ) crossPkgs
      );

      # Nix formatter

      # This applies the formatter that follows RFC 166, which defines a standard format:
      # https://github.com/NixOS/rfcs/pull/166

      # To format all Nix files:
      # git ls-files -z '*.nix' | xargs -0 -r nix fmt
      # To check formatting:
      # git ls-files -z '*.nix' | xargs -0 -r nix develop --command nixfmt --check
      formatter = forEachSupportedSystem ({ pkgs, ... }: pkgs.nixfmt);
    };
}
