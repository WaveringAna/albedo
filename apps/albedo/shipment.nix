{
  lib,
  stdenv,
  formats,
  gleam,
  beamPackages,
  workspaceLibraries,
  acpWire,
  gleamDigest,
  hex,
  kernelPython,
  iroh,
  bash,
  coreutils,
  ripgrep,
  openssh,
  makeWrapper,
  render,
  renderRemote,
  usageCore,
  extensions,
  resources,
}: let
  inherit (beamPackages) erlang;
  selected = lib.attrValues (lib.intersectAttrs byName resources);
  files = owners: lib.fileset.unions (lib.concatMap (owner: owner.files or []) owners);
  declaredFiles = files (lib.attrValues resources);
  bindingRoots =
    map (group: ../../python/bindings + "/${group}/albedo_plugins")
    (lib.attrNames (lib.filterAttrs (_: kind: kind == "directory") (builtins.readDir ../../python/bindings)));
  pluginTrees = [../../python/albedo_plugins] ++ bindingRoots;
  # Check all owners even when the shipment selects only a subset.
  unownedPlugins = lib.fileset.toList (lib.fileset.difference
    (lib.fileset.unions (map (lib.fileset.fileFilter (file: file.hasExt "py")) pluginTrees))
    declaredFiles);
  binaries = lib.concatMap (owner: owner.bin or []) selected;
  environment = lib.concatMap (owner:
    lib.concatLists (lib.mapAttrsToList (name: value: ["--set" name value]) (owner.env or {})))
  selected;
  # Exclude all declared assets first, then add the selected owners' union.
  # Several extensions may use the same helper.
  sources = lib.fileset.unions [
    (lib.fileset.difference
      (lib.fileset.unions [../../python ./priv])
      (lib.fileset.unions [
        ../../python/package.nix
        (lib.fileset.maybeMissing ../../python/.venv)
        ../../python/albedo_plugins
        ../../python/bindings
        declaredFiles
      ]))
    (files selected)
  ];
  daemonSource = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ./gleam.toml
      ./manifest.toml
      ./src
      (lib.fileset.intersection sources (lib.fileset.unions (map
        (path: lib.fileset.fileFilter (file: !file.hasExt "pyc") path)
        [../../python ./priv])))
    ];
  };
  project = builtins.fromTOML (builtins.readFile ./gleam.toml);
  locked =
    lib.listToAttrs (map (p: lib.nameValuePair p.name p)
      (builtins.fromTOML (builtins.readFile ./manifest.toml)).packages);
  entryModule = package:
    assert lib.assertMsg (lib.isDerivation package && package ? albedoExtension && builtins.match "[a-z][a-z0-9_]*" package.albedoExtension != null) "Expected a packaged Albedo extension";
      package.albedoExtension;
  bundledName = name: lib.hasPrefix "albedo_ext_" name && locked ? ${name};
  bundled = lib.filter (p: bundledName (entryModule p)) extensions;
  external = lib.filter (p: !(bundledName (entryModule p))) extensions;
  modules = map entryModule external;
  byName = lib.listToAttrs (map (p: lib.nameValuePair (entryModule p) p) bundled);
  dependencies = lib.filterAttrs (name: _: !(bundledName name) || byName ? ${name}) project.dependencies;
  projectFile = (formats.toml {}).generate "gleam.toml" (project
    // {
      inherit dependencies;
      erlang = (project.erlang or {}) // {extra_applications = modules;};
    });
  packageRequirements = p:
    if p.source == "local"
    then builtins.attrNames ((builtins.fromTOML (builtins.readFile (../.. + "/${lib.removePrefix "../../" p.path}/gleam.toml"))).dependencies or {})
    else p.requirements;
  runtime = builtins.genericClosure {
    startSet = map (key: {inherit key;}) (builtins.attrNames dependencies);
    operator = p: map (key: {inherit key;}) (packageRequirements locked.${p.key});
  };
  appName = p: p.otp_app or p.name;
  artifact = p:
    if byName ? ${p.name}
    then byName.${p.name}.library
    else if p.source == "hex"
    then "${hex}/${appName p}"
    else workspaceLibraries.${lib.removePrefix "../../" p.path};
  runtimeApps = map (p: locked.${p.key}) runtime;
  otpNames = lib.concatMapStringsSep "," (p: "${p.name}=${p.otp_app}") (lib.filter (p: appName p != p.name) runtimeApps);
  # Gleam's external declaration calls the constructor in the packaged BEAM.
  bindings =
    lib.imap0 (i: name: ''
      @external(erlang, "${name}", "extension")
      fn packaged_extension_${toString i}() -> extension.Extension
    '')
    modules;
  calls = lib.imap0 (i: _: "packaged_extension_${toString i}(),") modules;
  registerExtensions = lib.optionalString (modules != []) ''
    substituteInPlace src/albedo/assembly/composition/extensions.gleam \
      --replace-fail '// Packaged extension constructors.' '${lib.concatStringsSep "\n" calls}'
    cat >> src/albedo/assembly/composition/extensions.gleam <<'GLEAM'
    ${lib.concatStringsSep "\n" bindings}
    GLEAM
  '';
  installExtension = package: ''
    test -f ${lib.escapeShellArg "${package}/lib/${entryModule package}/ebin/${entryModule package}.beam"}
    for app in ${lib.escapeShellArg "${package}/lib"}/*; do
      name=$(basename "$app")
      test -f "$app/ebin/$name.app"
      if [[ -e "$out/lib/albedo/$name" ]]; then
        echo "Duplicate OTP application: $name" >&2
        exit 1
      fi
      for beam in "$app"/ebin/*.beam; do
        matches=("$out/lib/albedo"/*/ebin/"''${beam##*/}")
        if [[ -f ''${matches[0]} ]]; then
          echo "Duplicate BEAM module: ''${beam##*/}" >&2
          exit 1
        fi
      done
      cp -RL "$app" "$out/lib/albedo/$name"
    done
  '';
in
  assert lib.assertMsg (unownedPlugins == [])
  "Declare these Python plugins in an extension's runtime.files: ${lib.concatMapStringsSep ", " (lib.removePrefix "${toString ../..}/") (map toString unownedPlugins)}";
  assert lib.assertMsg (lib.length extensions == lib.length (lib.unique (map entryModule extensions))) "Duplicate Albedo extension package";
    stdenv.mkDerivation {
      pname = "albedo-daemon";
      inherit (builtins.fromTOML (builtins.readFile ./gleam.toml)) version;
      src = daemonSource;
      sourceRoot = "source/apps/albedo";
      passthru = {inherit extensions;};
      nativeBuildInputs = [gleam erlang makeWrapper];
      buildPhase = ''
        runHook preBuild
        chmod -R u+w src
        cp -R ${acpWire}/. .
        cp ${gleamDigest}/api_digest.gleam src/albedo/http/api_digest.gleam
        chmod -R u+w src
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME"
        rm priv/python
        cp -R ../../python priv/python
        chmod -R u+w priv/python
        registry=src/albedo/assembly/composition/extensions.gleam
        awk -v packages=${lib.escapeShellArg (lib.concatMapStringsSep " " entryModule bundled)} -f ${./registry.awk} "$registry" > registry.gleam
        mv registry.gleam "$registry"
        ${registerExtensions}
        cp ${projectFile} gleam.toml
        mkdir libs
        ${lib.concatMapStrings (p: "ln -s ${artifact p} libs/${appName p}\n") runtimeApps}
        gleam compile-package --no-dev --target erlang --package . --lib libs --out compiled --otp-app-names ${lib.escapeShellArg otpNames}
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out/lib/albedo $out/bin
        mkdir "$out/lib/albedo/albedo"
        cp -R compiled/ebin priv "$out/lib/albedo/albedo/"
        for app in libs/*; do
          dest="$out/lib/albedo/$(basename "$app")"
          mkdir "$dest"
          cp -RL "$app/ebin" "$dest/"
          if [[ -d "$app/priv" ]]; then cp -RL "$app/priv" "$dest/"; fi
        done
        ${lib.concatMapStrings installExtension external}
        cp ${./shipment-entrypoint.sh} "$out/lib/albedo/entrypoint.sh"
        chmod +x "$out/lib/albedo/entrypoint.sh"
        # Kernels import this python from the read-only store, where Python
        # cannot cache bytecode, so each would compile it again (megabytes per
        # kernel). Hash-checked, because the store resets every mtime.
        ${kernelPython}/bin/python3 -m compileall -q --invalidation-mode checked-hash \
          $out/lib/albedo/albedo/priv/python
        mkdir -p $out/lib/albedo/albedo/priv/bin
        ln -s ${render}/bin/albedo-render $out/lib/albedo/albedo/priv/bin/albedo-render
        ln -s ${renderRemote} $out/lib/albedo/albedo/priv/remote-render
        ln -s ${usageCore}/bin/usage $out/lib/albedo/albedo/priv/bin/usage
        mkdir -p $out/libexec/albedo
        install -m 755 ${iroh}/bin/albedo-iroh $out/libexec/albedo/albedo-iroh
        makeWrapper $out/lib/albedo/albedo/priv/bin/albedo-daemon $out/bin/albedo-daemon \
          --add-flags "$out/lib/albedo/entrypoint.sh run" \
          --set-default ALBEDO_BUILD $out/bin/albedo-daemon \
          --set-default ALBEDO_IROH_BIN $out/libexec/albedo/albedo-iroh \
          --set ALBEDO_KERNEL_PYTHON ${kernelPython}/bin/python3 \
          ${lib.escapeShellArgs environment} \
          --prefix PATH : ${lib.makeBinPath ([erlang kernelPython bash coreutils ripgrep render] ++ binaries)} \
          --suffix PATH : ${lib.makeBinPath [openssh]}
        runHook postInstall
      '';
      # Sealed last: fixup rewrites shebangs and strips files under priv.
      # Starting albedo checks that every runtime OTP application is shipped.
      postFixup = ''
        ALBEDO_BUILD_APP="$out/lib/albedo/albedo" ${erlang}/bin/erl +S 2:2 \
          -pa "$out/lib/albedo"/*/ebin -noshell \
          -eval '{ok, _} = application:ensure_all_started(albedo), {ok, nil} = albedo@lifecycle@build_identity:seal_build(unicode:characters_to_binary(os:getenv("ALBEDO_BUILD_APP"))), halt().'
      '';
      meta = {
        description = "coding agent daemon with its runtime and native helpers";
        license = with lib.licenses; [agpl3Only classpathException20];
        mainProgram = "albedo-daemon";
        platforms = lib.platforms.unix;
      };
    }
