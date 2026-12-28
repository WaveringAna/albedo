{
  symlinkJoin,
  makeBinaryWrapper,
  tui,
  baseDaemon,
  mkServer,
  extensions,
  web,
  render,
}: let
  daemon = baseDaemon.override {inherit extensions;};
  server = mkServer daemon tui;
in
  symlinkJoin {
    name = "albedo-${tui.version}";
    paths = [tui server];
    nativeBuildInputs = [makeBinaryWrapper];
    postBuild = ''
      for name in albedo albedo-{acp,tui,web}; do
        rm $out/bin/$name
        makeBinaryWrapper ${tui}/bin/$name $out/bin/$name --inherit-argv0 \
        --set-default ALBEDO_DAEMON ${daemon}/bin/albedo-daemon \
        --set-default ALBEDO_WEB_DIST ${web}
      done
    '';
    passthru = {
      inherit daemon tui render web extensions;
    };
    meta =
      tui.meta
      // {
        description = "coding agent daemon with a terminal client";
      };
  }
