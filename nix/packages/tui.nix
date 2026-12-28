{
  lib,
  stdenv,
  go_1_27,
  buildGoApplication,
  goProtocol,
  makeBinaryWrapper,
  wl-clipboard,
  xclip,
}: let
  clipboardTools = lib.optionals stdenv.hostPlatform.isLinux [wl-clipboard xclip];
  tuiSource = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../cli/go.mod
      ../../cli/go.sum
      ../../cli/cmd
      ../../cli/internal
      ../../cli/third_party
    ];
  };
in
  (buildGoApplication {
    pname = "albedo-client";
    version = "1.0.0";
    src = tuiSource;
    pwd = ../../cli;
    modules = ../../cli/gomod2nix.toml;
    go = go_1_27;
    modRoot = "cli";
    subPackages = ["cmd/albedo" "cmd/albedo-acp" "cmd/albedo-server" "cmd/albedo-tui" "cmd/albedo-web"];
    # Go unit tests (including storage helper tests against a daemon snapshot)
    # run with -race in tests.yml; skipping checkPhase here keeps albedo-client
    # decoupled from albedo-daemon so non-CLI changes hit Cachix.
    doCheck = false;
    disableGoCache = true;
    enableParallelBuilding = true;
    nativeBuildInputs = [makeBinaryWrapper];
    postPatch = ''
      cp -R ${goProtocol}/. cli/internal/daemon/protocol/
    '';
    postInstall = ''
      # Keep the dispatcher's siblings together. The server package owns the
      # public albedo-server command when both packages share a profile.
      mkdir -p $out/libexec
      mv $out/bin $out/libexec/albedo
      mkdir $out/bin
      for name in albedo albedo-{acp,tui,web}; do
        ln -s ../libexec/albedo/$name $out/bin/$name
      done
      wrapProgram $out/libexec/albedo/albedo-tui --inherit-argv0 \
        ${lib.optionalString (clipboardTools != []) "--prefix PATH : ${lib.makeBinPath clipboardTools}"}
    '';
    meta = {
      description = "Terminal client for Albedo";
      license = with lib.licenses; [agpl3Only classpathException20];
      mainProgram = "albedo";
      platforms = lib.platforms.unix;
    };
  })
  .overrideAttrs {
    # buildGoApplication passes pwd and modules through to stdenv.mkDerivation;
    # clear them so non-Go files under cli/ do not invalidate albedo-client.
    pwd = null;
    modules = null;
  }
