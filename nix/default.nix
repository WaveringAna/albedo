{inputs, ...}: {
  imports = [
    ./lib
    ./devShells.nix
    ./packages
    ./treefmt.nix
    ./home-manager.nix
  ];

  perSystem = {
    pkgs,
    system,
    ...
  }: let
    gomod2nixPkgs = inputs.gomod2nix.legacyPackages.${system};
    inherit (gomod2nixPkgs) buildGoApplication;
    gleam-openapi = pkgs.callPackage ./packages/gleam-openapi.nix {src = inputs.gleam-openapi;};
    apigen = pkgs.callPackage ./packages/apigen.nix {inherit buildGoApplication;};
    albedoCodegen =
      (pkgs.callPackage ./packages/codegen.nix {
        inherit (pkgs) gleam;
        inherit gleam-openapi apigen;
      })
      // {inherit gleam-openapi apigen;};
  in {
    # OTP 29 provides streaming zstd; avoid an overlay that rebuilds Gleam.
    _module.args.beamPackages = pkgs.beam.packages.erlang_29;

    _module.args.gleam = pkgs.gleam;
    _module.args.buildGoApplication = buildGoApplication;
    _module.args.gomod2nix = gomod2nixPkgs.gomod2nix.override {go = pkgs.go_1_27;};
    _module.args.albedoCodegen = albedoCodegen;
  };
}
