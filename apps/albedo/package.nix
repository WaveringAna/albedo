{
  perSystem = {
    mkGleamPackage,
    pkgs,
    beamPackages,
    gleam,
    workspaceLibraries,
    albedoCodegen,
    config,
    ...
  }: let
    bundled = pkgs.lib.filterAttrs (path: _: pkgs.lib.hasPrefix "extensions/" path) config.gleamProjects;
  in {
    gleamProjects."apps/albedo" = mkGleamPackage {
      dir = ./.;
      name = "albedo-daemon";
      check = false;
      package = pkgs.callPackage ./shipment.nix {
        inherit beamPackages gleam;
        kernelPython = config.packages.albedo-kernel-python;
        iroh = pkgs.callPackage ../../nix/packages/iroh.nix {};
        inherit workspaceLibraries;
        acpWire = albedoCodegen.gleamWire."apps/albedo";
        inherit (albedoCodegen) gleamDigest;
        hex = config.packages.workspace-hex;
        extensions = pkgs.lib.mapAttrsToList (_: project: project.package) bundled;
        resources = pkgs.lib.mapAttrs' (_: project: pkgs.lib.nameValuePair project.name project.runtime) bundled;
        inherit (config.packages) render usageCore;
        renderRemote = config.packages.render-remote;
      };
    };
  };
}
