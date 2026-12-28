{
  lib,
  go_1_27,
  buildGoApplication,
}: let
  apigenSource = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../cli/tools/apigen/go.mod
      ../../cli/tools/apigen/go.sum
      (lib.fileset.fileFilter (file: file.hasExt "go" || file.hasExt "tmpl") ../../cli/tools/apigen)
    ];
  };
in
  (buildGoApplication {
    pname = "albedo-apigen";
    version = "1.0.0";
    src = apigenSource;
    pwd = ../../cli/tools/apigen;
    modules = ../../cli/tools/apigen/gomod2nix.toml;
    go = go_1_27;
    modRoot = "cli/tools/apigen";
    subPackages = ["."];
    doCheck = false;
    disableGoCache = true;
    postInstall = ''
      mv $out/bin/apigen $out/bin/albedo-apigen
    '';
    meta = {
      description = "OpenAPI protocol and digest generator for Albedo";
      mainProgram = "albedo-apigen";
      platforms = lib.platforms.unix;
    };
  })
  .overrideAttrs {
    pwd = null;
    modules = null;
  }
