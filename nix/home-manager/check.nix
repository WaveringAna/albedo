# Compare actual home-manager rendering with the samples consumed by Go tests.
{
  inputs,
  self,
  pkgs,
}: let
  inherit (pkgs) lib;
  evaluatePlatform = system: import ./evaluation.nix {inherit inputs self system;};
  nativeSystem = pkgs.stdenv.hostPlatform.system;
  native = evaluatePlatform nativeSystem;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  fixtures = ../../cli/internal/platform/loginservice/testdata/home-manager;
  fixtureName =
    if isLinux
    then "daemon.service"
    else "daemon.plist";
  escapeSystemdWord = lib.escape ["\\" "\""];
  escapeSystemdSpecifiers = lib.replaceStrings ["%"] ["%%"];
  inherit (native.rendered) service;
  inherit (service) source;
  settingsActivation = native.rendered.settings.activation;
  directoryEntry = pkgs.writeText "albedo-home-entry" service.activation.albedoHome;
  preflightEntry = pkgs.writeText "albedo-home-preflight" service.activation.checkAlbedoHome;
  settingsEntry = pkgs.writeText "albedo-settings-entry" settingsActivation.albedoSettings;
  mcpOverrideEntry = pkgs.writeText "albedo-mcp-override-entry" native.rendered.mcpOverride.activation.albedoSettings;
  mcpSettingsEntry = pkgs.writeText "albedo-mcp-settings-entry" native.rendered.mcpImport.activation.albedoSettings;
  settingsPreflight = pkgs.writeText "albedo-settings-preflight" settingsActivation.checkAlbedoSettings;
  specialHome = "${native.specialHomeDirectory}/.albedo";
  escapedSpecialHome = escapeSystemdSpecifiers specialHome;
in
  assert native.passed;
    pkgs.runCommand "albedo-home-manager-check" {
      nativeBuildInputs = [pkgs.jq];
      homeManagerHelper = "${inputs.home-manager}/lib/bash/home-manager.sh";
    } ''
      substitute ${source} normalized \
        ${lib.optionalString (!isLinux) ''--replace-fail ${lib.escapeShellArg service.path} '@PATH@' ''}\
        --replace-fail ${lib.escapeShellArg "${native.homeDirectory}/.albedo"} '@HOME@' \
        --replace-fail ${lib.escapeShellArg service.executable} '@EXECUTABLE@'
      ${lib.optionalString (!isLinux) ''
        test -x ${lib.escapeShellArg service.bundle}
        ALBEDO_BIN=/bin/echo ${lib.escapeShellArg service.bundle} ok | grep -qx ok
        substituteInPlace normalized \
          --replace-fail ${lib.escapeShellArg native.serviceName} '@LABEL@' \
          --replace-fail ${lib.escapeShellArg service.targetBin} '@BIN@'
        sed 's|/bin/sh /nix/store/[^ ]*-launchd-certificate-environment ||' normalized > normalized.tmp
        mv normalized.tmp normalized
      ''}
      diff -u ${fixtures}/${fixtureName} normalized

      substitute ${directoryEntry} entry --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${preflightEntry} preflight --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${settingsEntry} settings-entry --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${mcpOverrideEntry} mcp-override-entry --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${mcpSettingsEntry} mcp-settings-entry --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      substitute ${settingsPreflight} settings-preflight --replace-fail ${lib.escapeShellArg native.homeDirectory} "$TMPDIR/private"
      source ${./check-home.sh}

      # Check Home Manager's installed link, including the skill's resources.
      skill=${native.rendered.clientSkills.homeFiles}/.albedo/skills/example
      test -L "$skill"
      cmp ${native.skillDirectory}/SKILL.md "$skill/SKILL.md"
      cmp ${native.skillDirectory}/resources/example.txt "$skill/resources/example.txt"

      mkdir "$out"
      cp normalized "$out/${fixtureName}"
      cp ${source} "$out/generated-${fixtureName}"
      cp ${directoryEntry} "$out/directory-entry"
      ${lib.optionalString isLinux (let
        special = native.rendered.both;
      in ''
        cp ${special.source} "$out/special.service"
        substitute "$out/special.service" special-normalized \
          --replace-fail ${lib.escapeShellArg (escapeSystemdWord escapedSpecialHome)} '@HOME@' \
          --replace-fail ${lib.escapeShellArg escapedSpecialHome} '@HOME@' \
          --replace-fail ${lib.escapeShellArg special.executable} '@EXECUTABLE@'
        diff -u ${fixtures}/daemon.service special-normalized

        # The test packages print their effective PATH. Exercise the actual
        # ExecStart launchers, including a profile path with shell metacharacters.
        web=$(cut -d '"' -f2 < <(grep '^ExecStart=' ${native.rendered.webOnly.source}))
        test "$(basename "$web")" = albedo-web
        inherited=/run/wrappers/bin:/custom/bin:/run/current-system/sw/bin
        for program in ${service.executable} "$web"; do
          actual=$(PATH="$inherited" "$program")
          [[ "$actual" == "$inherited:"* ]]
          [[ ":$actual:" == *:${lib.escapeShellArg service.profileBin}:* ]]
          [[ ":$actual:" == *:/nix/var/nix/profiles/default/bin:* ]]
        done
        cold=$(PATH=/usr/bin:/bin ${special.executable})
        [[ "$cold" == /usr/bin:/bin:${lib.escapeShellArg special.profileBin}:${pkgs.nix}/bin:* ]]
      '')}
    ''
