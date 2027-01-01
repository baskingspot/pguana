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
      imports = with inputs.baskingspot.flakeModules; [
        base
        shed
        (zig.fromBuildZon { file = ./build.zig.zon; })
      ];

      perSystem =
        { pkgs, config, ... }:
        let
          shell =
            postgres:
            pkgs.mkShell {
              inputsFrom = with config.devShells; [
                base
                shed
                zig
              ];
              packages = [
                postgres
                postgres.pg_config
              ];
            };
        in
        {
          devShells.default = shell pkgs.postgresql_18;
          devShells.pg19 = shell pkgs.postgresql_19;
        };
    };
}
