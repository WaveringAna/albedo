{
  lib,
  stdenv,
  fetchzip,
  symlinkJoin,
  rust,
  rustPlatform,
  cargo-zigbuild,
  render,
}:
# Static Linux builds of albedo-render that remote kernels stage over SSH, laid
# out as linux-<arch>/albedo-render.
#
# Every host cross-compiles both with prebuilt tools: the official Rust
# toolchain, its musl standard libraries, and Zig as the C compiler and linker.
# Do not use pkgsCross or pkgsStatic here. Their GCC and rustc are missing from
# cache.nixos.org for macOS, so installing Albedo would compile both.
let
  # The official toolchain, because a standard library only links with the exact
  # compiler that built it.
  inherit (rust.packages.prebuilt) cargo rustc;
  # NAR hashes of the unpacked rust-std archives. When a nixpkgs update changes
  # the Rust version, the build fails here and prints the new ones.
  stdHashes = {
    x86_64 = "sha256-cEMdtgesOWM7TDzTLktkefYNsGMQxcympw7R5Rxugxs=";
    aarch64 = "sha256-1ny0XP1c3iJlzV4o2UCjREJnGsQJ6YJ7Dgoavy2Gr4I=";
  };
  targetFor = arch: "${arch}-unknown-linux-musl";
  # The version in the name makes a new release a new store path. Without it,
  # Nix would reuse the old library for as long as its hash is listed.
  stdFor = arch: hash:
    fetchzip {
      name = "rust-std-${rustc.version}-${targetFor arch}";
      url = "https://static.rust-lang.org/dist/rust-std-${rustc.version}-${targetFor arch}.tar.xz";
      inherit hash;
    };
  sysroot = symlinkJoin {
    name = "rust-std-${rustc.version}-linux-musl";
    paths = lib.mapAttrsToList (arch: hash: "${stdFor arch hash}/rust-std-${targetFor arch}") stdHashes;
  };
  arches = lib.attrNames stdHashes;
in
  stdenv.mkDerivation {
    pname = "albedo-render-remote";
    inherit (render) version src cargoDeps;
    nativeBuildInputs = [cargo rustc cargo-zigbuild rustPlatform.cargoSetupHook];
    env = {
      # Cargo applies these to the Linux targets only, so build scripts keep the
      # toolchain's own standard library.
      RUSTFLAGS = "--sysroot ${sysroot} -C target-feature=+crt-static";
      # Zig defines NDEBUG in optimized builds, unlike GCC and Clang, and some
      # grammars refuse to compile without assertions.
      TARGET_CFLAGS = "-UNDEBUG";
    };
    buildPhase = ''
      runHook preBuild
      export HOME="$TMPDIR/home"
      export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
      export CARGO_ZIGBUILD_CACHE_DIR="$TMPDIR/cargo-zigbuild"
      cargo zigbuild --release --frozen -j "$NIX_BUILD_CORES" \
        ${lib.concatMapStringsSep " " (arch: "--target ${targetFor arch}") arches}
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      ${lib.concatMapStrings (arch: ''
          install -Dm755 target/${targetFor arch}/release/albedo-render $out/linux-${arch}/albedo-render
        '')
        arches}
      runHook postInstall
    '';
    # Cargo already stripped them, and the host's tools may not read Linux
    # binaries.
    dontFixup = true;
    meta = render.meta // {description = "static Linux builds of albedo-render for remote kernels";};
  }
