{
  lib,
  fetchgit,
  rustPlatform,
}:
rustPlatform.buildRustPackage {
  pname = "deslop-please";
  version = "0.3.0-gleam";
  src = fetchgit {
    url = "https://tangled.org/albedo.sh/deslop-please-gleam";
    rev = "ee7defb288ddf7942dc9766bd4fed8885ed5f745";
    hash = "sha256-HS1rMxw+XbiHjAXSo8i1htIva5Z3d1NCdZhHHBexTA4=";
  };
  cargoHash = "sha256-YHmupbo+SJ6jzTqRUsAgZfzCzWiB7RIu+/i6E4Edc00=";
  meta = {
    description = "Check module boundaries and test determinism";
    license = lib.licenses.mit;
    mainProgram = "deslop-please";
  };
}
