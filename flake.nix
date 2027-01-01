{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      flake.templates.default = {
        path = ./starter;
        description = "Write a PostgreSQL extension in Zig with pguana";
      };

      # imports and inputsFrom below mirror each other. The toolchain is picked
      # once, from build.zig.zon: the floor names the release line, and the
      # newest patch in it is the compiler. A template is copied before `zig
      # init` writes the manifest, so `fallback` is the line to start from.
      imports = with inputs.baskingspot.flakeModules; [
        base
        docs
        shell
        shed
        (zig.fromBuildZon {
          file = ./build.zig.zon;
          fallback = "0.17";
        })
      ];

      perSystem =
        { pkgs, config, ... }:
        let
          shellInputs = [
            config.devShells.base
            config.devShells.docs
            config.devShells.shell
            config.devShells.shed
            config.devShells.zig
          ];
        in
        {
          devShells.default = pkgs.mkShell {
            inputsFrom = shellInputs;

            # Project-specific tools. PostgreSQL 18 is the default development
            # server and headers; pg_config is the separate nixpkgs wrapper
            # that points at the store paths.
            packages = with pkgs; [
              clang-tools
              postgresql_18
              postgresql_18.pg_config
            ];
          };

          # The same shell against PostgreSQL 19. CI runs `just ci` in both
          # shells.
          devShells.pg19 = pkgs.mkShell {
            inputsFrom = shellInputs;
            packages = with pkgs; [
              clang-tools
              postgresql_19
              postgresql_19.pg_config
            ];
          };
        };
    };
}
