# One derivation per workspace package: it compiles the package on its own
# manifest, checks its formatting, and runs its tests. The output holds the
# compiled application and the package's public interface.
#
# Dependencies are explicit inputs, never compiled again inside a package's
# check (robot-docs/workspace-packages.md#nix):
# - `workspace-hex` compiles every Hex package the root manifest locks once. A
#   package seeds the ones it locks at the root's version and checksum, which
#   test/packages.sh requires of its production closure; any other compiles
#   from source in its own build.
# - Each path dependency, a workspace package or a patched copy under vendor/,
#   has a library derivation: its src/ compiled alone with
#   `gleam compile-package --no-dev`, against the libraries of its own
#   dependencies. It holds no tests and does not read them, so a change to a
#   package's tests rebuilds only that package's check.
{
  lib,
  stdenv,
  callPackage,
  gleam,
  beamPackages,
  gleamWire ? {},
  projects,
  python3,
}: let
  workspace = callPackage ../packages/workspace-packages.nix {};
  # esqlite, which sqlight wraps, loads the pc plugin during its Rebar3 build,
  # which cannot fetch plugins from Hex inside the Nix sandbox.
  rebar3 = beamPackages.rebar3WithPlugins {plugins = lib.unique (lib.concatMap (project: project.rebarPlugins or []) (lib.attrValues projects));};
  gleamDeps = callPackage ../packages/gleam-deps.nix {};
  nativeBuildInputs = [gleam beamPackages.erlang rebar3];
  readToml = file: builtins.fromTOML (builtins.readFile file);
  rootHex =
    lib.listToAttrs (map (p: lib.nameValuePair p.name p)
      (lib.filter (p: p.source == "hex") (readToml (workspace.repo + "/apps/albedo/manifest.toml")).packages));
  # The directory under build/dev/erlang a locked package compiles into.
  appDir = p: p.otp_app or p.name;
  sameAsRoot = p: rootHex ? ${p.name} && rootHex.${p.name}.version == p.version && rootHex.${p.name}.outer_checksum == p.outer_checksum;

  # A scratch project that requires each of the root's Hex packages at its
  # locked version, with a manifest that already agrees, so gleam compiles
  # them all without resolving anything.
  hexRequirements = lib.concatMapStrings (p: "${p.name} = { version = \"== ${p.version}\" }\n") (lib.attrValues rootHex);
  hexManifest = builtins.toFile "manifest.toml" (''
      packages = [
    ''
    + lib.concatMapStrings (p: ''
      { name = "${p.name}", version = "${p.version}", build_tools = ${builtins.toJSON p.build_tools}, requirements = ${builtins.toJSON p.requirements}, ${lib.optionalString (p ? otp_app) "otp_app = \"${p.otp_app}\", "}source = "hex", outer_checksum = "${p.outer_checksum}" },
    '') (lib.attrValues rootHex)
    + ''
      ]

      [requirements]
    ''
    + hexRequirements);
  hex = stdenv.mkDerivation {
    name = "albedo-workspace-hex";
    dontUnpack = true;
    inherit nativeBuildInputs;
    buildPhase = ''
      runHook preBuild
      export HOME="$TMPDIR/home"
      mkdir -p "$HOME" project/src
      cd project
      printf 'name = "albedo_workspace_hex"\nversion = "1.0.0"\ntarget = "erlang"\n\n[dependencies]\n%s' '${hexRequirements}' > gleam.toml
      cp ${hexManifest} manifest.toml
      ${(gleamDeps {packages = lib.attrValues rootHex;}).stage}
      gleam build
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -R build/dev/erlang/. $out/
      rm -rf $out/albedo_workspace_hex
      runHook postInstall
    '';
  };

  # Library derivations, by each path dependency's directory from the root.
  relative = path: lib.removePrefix (toString workspace.repo + "/") (toString path);
  pathDeps = dir:
    lib.filter (d: d.spec ? path)
    (lib.mapAttrsToList (name: spec: {inherit name spec;}) ((readToml (dir + "/gleam.toml")).dependencies or {}));
  libraryOf = dir: libraries.${relative dir};
  buildLibrary = dir: let
    config = readToml (dir + "/gleam.toml");
    rel = relative dir;
    deps = map (d: {
      inherit (d) name;
      drv = libraryOf (dir + "/${d.spec.path}");
    }) (pathDeps dir);
    otpApps =
      lib.concatStringsSep "," (map (p: "${p.name}=${p.otp_app}")
        (lib.filter (p: p ? otp_app && p.otp_app != p.name) (lib.attrValues rootHex)));
  in
    stdenv.mkDerivation {
      pname = "albedo-gleam-lib-${config.name}";
      inherit (config) version;
      src = lib.fileset.toSource {
        root = workspace.repo;
        fileset = lib.fileset.unions (workspace.compiled dir);
      };
      sourceRoot = "source/${rel}";
      inherit nativeBuildInputs;
      buildPhase = ''
        runHook preBuild
        ${lib.optionalString (gleamWire ? ${rel}) ''
          chmod -R u+w .
          mkdir -p src
          cp -R ${gleamWire.${rel}}/. .
          chmod -R u+w src
        ''}
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME" "$TMPDIR/lib"
        for app in ${hex}/*/; do ln -s "$app" "$TMPDIR/lib/"; done
        ${lib.concatMapStrings (d: "ln -s ${d.drv} \"$TMPDIR/lib/${d.name}\"\n") deps}
        gleam compile-package --target erlang --no-dev --package . --out "$TMPDIR/out" \
          --lib "$TMPDIR/lib" ${lib.optionalString (otpApps != "") "--otp-app-names ${otpApps}"}
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        # Materialize the priv tree that Gleam links to the build source.
        cp -RL "$TMPDIR/out" "$out"
        runHook postInstall
      '';
    };
  libraryPaths = lib.unique (lib.concatMap (project: let
    inherit (project) dir;
    manifest = readToml (dir + "/manifest.toml");
  in
    [(relative dir)]
    ++ map (p: relative (dir + "/${p.path}"))
    (lib.filter (p: p.source == "local") manifest.packages))
  (lib.attrValues projects));
  libraries = lib.genAttrs libraryPaths (path: buildLibrary (workspace.repo + "/${path}"));

  build = dir: let
    config = readToml (dir + "/gleam.toml");
    inherit (config) name;
    rel = relative dir;
    manifestFile = dir + "/manifest.toml";
    locked = (readToml manifestFile).packages;
    # The path dependencies its manifest locks, transitive ones included, by
    # their paths from this package, such as ../albedo_protect or
    # ../../vendor/mist. Their tests are not part of the source.
    local = lib.filter (p: p.source == "local") locked;
    seededHex = lib.filter (p: p.source == "hex" && sameAsRoot p) locked;
    usesContainedReads = name == "albedo_file" || lib.any (p: p.name == "albedo_file") local;
    wirePaths = lib.filter (p: gleamWire ? ${p}) ([rel] ++ map (p: relative (dir + "/${p.path}")) local);
  in
    stdenv.mkDerivation {
      pname = name;
      inherit (config) version;
      # Rooted at the repository, so each path dependency's relative path
      # resolves to the same place it does in a checkout.
      src = lib.fileset.toSource {
        root = workspace.repo;
        fileset = lib.fileset.unions (workspace.compiled dir
          ++ [
            manifestFile
            (lib.fileset.maybeMissing (dir + "/test"))
          ]
          ++ lib.concatMap (p: workspace.compiled (dir + "/${p.path}")) local);
      };
      sourceRoot = "source/${rel}";
      nativeBuildInputs = nativeBuildInputs ++ lib.optional usesContainedReads python3;
      # The sandbox starts with the C locale. File APIs still use UTF-8 paths.
      env = lib.optionalAttrs usesContainedReads {ERL_AFLAGS = "+fnu";};
      buildPhase = ''
        runHook preBuild
        ${lib.optionalString (wirePaths != []) ''
          repo_root="$(cd ../.. && pwd)"
          ${lib.concatMapStrings (p: ''
              chmod -R u+w "$repo_root/${p}"
              mkdir -p "$repo_root/${p}/src"
              cp -R ${gleamWire.${p}}/. "$repo_root/${p}/"
              chmod -R u+w "$repo_root/${p}/src"
            '')
            wirePaths}
        ''}
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME" build/dev/erlang
        ${(gleamDeps (readToml manifestFile)).stage}
        cp ${hex}/fingerprint build/dev/erlang/
        ${lib.concatMapStrings (p: "cp -R ${hex}/${appDir p} build/dev/erlang/\n") seededHex}
        ${lib.concatMapStrings (p: "cp -R ${libraries.${relative (dir + "/${p.path}")}} build/dev/erlang/${p.name}\n") local}
        chmod -R u+w build/dev/erlang
        gleam build --warnings-as-errors
        runHook postBuild
      '';
      doCheck = true;
      checkPhase = ''
        runHook preCheck
        if [ -d test ]; then
          gleam format --check src test
          gleam test
        else
          gleam format --check src
        fi
        runHook postCheck
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out/lib/${name}
        cp -R build/dev/erlang/${name}/ebin $out/lib/${name}/
        if [ -d build/dev/erlang/${name}/priv ]; then
          cp -RL build/dev/erlang/${name}/priv $out/lib/${name}/
        fi
        gleam export package-interface --out $out/package-interface.json
        runHook postInstall
      '';
      passthru =
        {library = libraryOf dir;}
        // lib.optionalAttrs (lib.hasPrefix "extensions/" (relative dir)) {
          albedoExtension = name;
        };
      meta = {
        description = config.description or "albedo workspace Gleam package ${name}";
        license = map lib.meta.getLicenseFromSpdxId config.licences;
        platforms = lib.platforms.unix;
      };
    };
in {inherit build libraries hex rebar3;}
