{
  lib,
  rustPlatform,
  onnxruntime,
}:
rustPlatform.buildRustPackage {
  pname = "albedo-model";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../../native/model;
    fileset = lib.fileset.unions [
      ../../native/model/Cargo.toml
      ../../native/model/Cargo.lock
      ../../native/model/src
      ../../native/model/tests
    ];
  };
  cargoLock.lockFile = ../../native/model/Cargo.lock;
  # The Cargo setup hook asks for the system's Oniguruma. Compile the bundled one
  # instead, so every build of the runner has the same.
  preBuild = ''
    export RUSTONIG_SYSTEM_LIBONIG=0
  '';
  preCheck = ''
    export ALBEDO_ONNXRUNTIME_LIB=${onnxruntime}/lib/${onnxruntime.library}
  '';
  # Where src/main.rs looks for the library beside its own executable.
  postInstall = ''
    mkdir -p $out/lib/onnxruntime
    ln -s ${onnxruntime}/lib/${onnxruntime.library} $out/lib/onnxruntime/
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    env -u ALBEDO_ONNXRUNTIME_LIB $out/bin/albedo-model </dev/null | grep -aF '"event":"ready"'
    runHook postInstallCheck
  '';
  meta = {
    description = "runs local ONNX text classifiers on the CPU for the albedo daemon";
    license = with lib.licenses; [agpl3Only classpathException20];
    mainProgram = "albedo-model";
    inherit (onnxruntime.meta) platforms;
  };
}
