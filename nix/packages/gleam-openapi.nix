{
  lib,
  rustPlatform,
  src,
}:
rustPlatform.buildRustPackage {
  pname = "gleam-openapi";
  version = (builtins.fromTOML (builtins.readFile "${src}/Cargo.toml")).package.version;
  inherit src;
  cargoLock.lockFile = "${src}/Cargo.lock";
  # Upstream integration tests fetch Gleam packages. Check Albedo's generated
  # sources and compile them with our locked Hex dependencies in the gate.
  doCheck = false;
  meta = {
    description = "Generate Gleam types and codecs from OpenAPI";
    license = lib.licenses.mit;
    mainProgram = "gleam-openapi";
  };
}
