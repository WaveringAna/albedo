{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  binutils-unwrapped,
}:
# Microsoft's own CPU build of ONNX Runtime, for native/model. Every platform
# gets one version this way, without the OpenVINO closure that nixpkgs links on
# x86-64 Linux.
#
# Stay below 1.29 until an alternative is found. From that release the official
# Linux and macOS builds report usage to Microsoft by default, and albedo-model
# reads secrets. The install check refuses a library that names the endpoint.
let
  version = "1.28.2";
  builds = {
    aarch64-darwin = {
      name = "osx-arm64";
      hash = "sha256-xPzqz8U3ZdCGnckYDDHskQVNFJAXqZ0egP/ijceVlt4=";
    };
    aarch64-linux = {
      name = "linux-aarch64";
      hash = "sha256-8CCz0xEGzH2wOIm0pcIefDjOSgmtJhGcEdGtbT+g7AQ=";
    };
    x86_64-linux = {
      name = "linux-x64";
      hash = "sha256-1yCbh1Gye4YrDHYzLC4g4gM5bttdq3AOz0u0hc8UdBU=";
    };
  };
  build = builds.${stdenv.hostPlatform.system} or (throw "No ONNX Runtime build for ${stdenv.hostPlatform.system}");
  library = "libonnxruntime${stdenv.hostPlatform.extensions.sharedLibrary}";
in
  stdenv.mkDerivation {
    pname = "albedo-onnxruntime";
    inherit version;
    src = fetchurl {
      url = "https://github.com/microsoft/onnxruntime/releases/download/v${version}/onnxruntime-${build.name}-${version}.tgz";
      inherit (build) hash;
    };
    nativeBuildInputs = lib.optional stdenv.hostPlatform.isLinux autoPatchelfHook;
    buildInputs = lib.optional stdenv.hostPlatform.isLinux (lib.getLib stdenv.cc.cc);
    dontBuild = true;
    installPhase = ''
      runHook preInstall
      install -Dm755 lib/${library} $out/lib/${library}
      install -Dm644 -t $out/share/doc/onnxruntime LICENSE ThirdPartyNotices.txt
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      if ${binutils-unwrapped}/bin/strings -a $out/lib/${library} | grep -F data.microsoft.com; then
        echo "This ONNX Runtime build contains telemetry" >&2
        exit 1
      fi
      runHook postInstallCheck
    '';
    passthru.library = library;
    meta = {
      description = "ONNX Runtime CPU library for albedo-model";
      homepage = "https://onnxruntime.ai";
      license = lib.licenses.mit;
      platforms = lib.attrNames builds;
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
    };
  }
