{
  description = "Minimal development environment with Python, LaTeX, and Node.js";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    # Pinned nixpkgs for specific package versions
    nixpkgs-pinned.url = "github:NixOS/nixpkgs/87f3f67a7bf3f84ebe1f6154b50fbb71c4ee8f5c";

    nixpkgs-new-pinned.url = "github:NixOS/nixpkgs/8703905b226eedc7d5c8bb360cd4e24283b5ea8f";
  };
  outputs = {
    nixpkgs,
    flake-utils,
    nixpkgs-pinned,
    nixpkgs-new-pinned,
    ...
  }:
    flake-utils.lib.eachDefaultSystem (system: let
      pkgs = import nixpkgs {
        inherit system;
        config = {
          allowUnfree = true;
        };
      };
      pkgs-pinned = import nixpkgs-pinned {
        inherit system;
        config = {
          allowUnfree = true;
        };
      };

      pkgs-new-pinned = import nixpkgs-new-pinned {
        inherit system;
        config = {
          allowUnfree = true;
        };
      };
    in {
      devShells.default = pkgs.mkShell {
        buildInputs = with pkgs;
          [
            # Node.js
            nodejs_24
            yarn
            # Development tools
            fish
            fx
            jq
            vi-mongo
            ollama
            bat
            sshpass
            tart
            docker
            docker-compose
                        python3

            cargo
            rustc
            rustup
          ]
          ++ [
            # Pinned packages from specific commit
            # pkgs-new-pinned.chromium # pinned google chrome to 141.0.7390.123
            # pkgs-new-pinned.google-chrome # pinned google chrome to 141.0.7390.123
            # pkgs-pinned.chromedriver
          ];

        shellHook = ''
          export IN_NIX_SHELL=1
          export NODE_OPTIONS="--max-old-space-size=8192 --max-semi-space-size=512 --expose-gc"
          # Alternative heap size options (comment out above and uncomment one below to use):
          # NODE_OPTIONS=--max-old-space-size=4096 --expose-gc     # 4GB heap
          # NODE_OPTIONS=--max-old-space-size=16384 --expose-gc    # 16GB heap

          # Source the init script so exports persist in this shell
          if [ -f ./scripts/init_env.sh ]; then
            . ./scripts/init_env.sh
            configure_puppeteer_chromes || true
          fi
        '';
      };
    });
}
