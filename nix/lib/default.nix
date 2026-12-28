{lib, ...}: {
  perSystem = {
    config,
    pkgs,
    gleam,
    beamPackages,
    albedoCodegen,
    ...
  }: let
    workspace = import ./workspace.nix {
      inherit (pkgs) lib stdenv callPackage;
      python3 = pkgs.python315;
      inherit gleam beamPackages;
      inherit (albedoCodegen) gleamWire;
      projects = config.gleamProjects;
    };
  in {
    options.gleamProjects = lib.mkOption {
      type = lib.types.lazyAttrsOf lib.types.raw;
      internal = true;
      default = {};
      description = "Colocated Gleam project configuration, keyed by repository path.";
    };
    config = {
      _module.args.workspaceLibraries = workspace.libraries;
      _module.args.gleamRebar3 = workspace.rebar3;
      _module.args.mkGleamPackage = import ./mkGleamPackage.nix {
        inherit workspace;
      };
      packages =
        lib.listToAttrs (map (project: lib.nameValuePair project.name project.package)
          (lib.attrValues config.gleamProjects))
        // {workspace-hex = workspace.hex;};
      checks =
        lib.listToAttrs (map (project: lib.nameValuePair project.name project.package)
          (lib.filter (project: project.check) (lib.attrValues config.gleamProjects)))
        // {workspace-hex = workspace.hex;};
    };
  };
}
