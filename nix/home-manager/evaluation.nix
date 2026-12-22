# Evaluate the public module on both platforms without building the full package.
{
  inputs,
  self,
  system,
}: let
  pkgs = inputs.nixpkgs.legacyPackages.${system};
  inherit (pkgs) lib;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  homeDirectory = "/tmp/albedo-home-manager-check";
  specialHomeDirectory = "/tmp/albedo home % $ \"";
  serviceName =
    if isLinux
    then "albedo"
    else "systems.albedo.daemon";
  customPath = "/custom/bin:/usr/bin";
  samplePackage = (pkgs.writeShellScriptBin "albedo" ''printf '%s\n' "$PATH"'').overrideAttrs (_: {
    name = "custom-daemon";
    meta = {};
  });
  evaluate = settings:
    inputs.home-manager.lib.homeManagerConfiguration {
      inherit pkgs;
      modules = [
        self.homeModules.default
        # Home Manager's nixpkgs module imports nixpkgs again for every
        # evaluation; this check would hold dozens of identical instances.
        {_module.args.pkgs = lib.mkForce pkgs;}
        {
          home = {
            username = "albedo-check";
            inherit homeDirectory;
            stateVersion = "25.11";
          };
        }
        {config = settings;}
      ];
    };
  settings = {
    capabilities.global.skills.example = false;
    config = {
      active = "local";
      providers.local.model = "declared";
      models = ["declared"];
    };
    extensions.subagents.maxOpenChildren = 8;
    picker.thinking = true;
  };
  settingsModule = declarations: {
    services.albedo = {
      enable = true;
      package = samplePackage;
      settings = declarations;
    };
  };
  settingsCase = declarations: evaluate (settingsModule declarations);
  triggers = evaluated:
    map toString (
      if isLinux
      then evaluated.config.systemd.user.services.albedo.Unit.X-Restart-Triggers or []
      else evaluated.config.launchd.agents.albedo-daemon.restartTriggers or []
    );
  skillDirectory = pkgs.linkFarm "albedo-example-skill" [
    {
      name = "SKILL.md";
      path = pkgs.writeText "example-skill" ''
        ---
        name: example
        description: Example skill.
        ---
        Read resources/example.txt.
      '';
    }
    {
      name = "resources/example.txt";
      path = pkgs.writeText "example-resource" "Skill resource.\n";
    }
  ];
  # programs.mcp.servers as a user would write them, covering each shape
  # Albedo imports differently.
  sharedMcpServers = {
    everything = {
      command = "npx";
      args = ["-y" "@modelcontextprotocol/server-everything"];
      env.LOG_LEVEL = "debug";
      # Albedo-only fields pass through the shared schema.
      callTimeoutMs = 30000;
    };
    # The secret file does not exist: evaluation must never read it.
    codeberg = {
      command = "/path/to/forgejo-mcp";
      args = ["transport" "stdio"];
      env.FORGEJO_ACCESS_TOKEN.file = "/run/secrets/missing-codeberg-token";
    };
    context7 = {
      url = "https://mcp.context7.com/mcp";
      headers = {
        CONTEXT7_API_KEY = "{env:CONTEXT7_API_KEY}";
        X-Client = "albedo";
      };
    };
    # A token named inside the header, the shape home-manager's other clients
    # use. Albedo imports it as bearerTokenEnvVar and drops that one header.
    token = {
      url = "https://mcp.example.com/mcp";
      headers = {
        Authorization = "Bearer {env:MCP_TOKEN}";
        X-Client = "albedo";
      };
    };
  };
  mcpModule = {
    servers ? sharedMcpServers,
    sharedEnabled ? true,
    # Pass integration = {}; to test the module's default.
    integration ? {enableMcpIntegration = true;},
    settings ? {},
  }: {
    programs.mcp = {
      enable = sharedEnabled;
      inherit servers;
    };
    services.albedo =
      integration
      // {
        enable = true;
        package = samplePackage;
        inherit settings;
      };
  };
  mcpCase = arguments: evaluate (mcpModule arguments);
  skillLinked = evaluated: [
    (lib.assertMsg (evaluated.config.home.file.".albedo/skills/example".source == skillDirectory) "Skill directory is not linked")
  ];
  samePackage = evaluated: [
    (lib.assertMsg (evaluated.config.services.albedo.package == evaluated.config.programs.albedo.package) "Service package does not default to the client package")
  ];
  # The service files and activation entries check.nix compares with the
  # fixtures, as strings.
  serviceFiles = configuration: let
    # home-manager exposes its rendered agent directory in this builder command.
    # Retain its context so comparing the plist builds the upstream renderer.
    agentDirectory = let
      command = configuration.home.extraBuilderCommands;
      matched = builtins.match ''.*ln -s "([^"]+)" \$out/LaunchAgents.*'' command;
    in
      builtins.appendContext (builtins.head matched) (builtins.getContext command);
  in {
    source =
      if isLinux
      then "${configuration.xdg.configFile."systemd/user/${serviceName}.service".source}"
      else "${agentDirectory}/${serviceName}.plist";
    path = expectedPath configuration;
    profileBin = "${configuration.home.profileDirectory}/bin";
    executable = configuration.services.albedo.daemonProgram;
    targetBin = lib.getExe' configuration.services.albedo.package "albedo";
    # The program may be home-manager's application-directory copy, which only
    # exists after activation. This is the same binary in the store.
    bundle =
      if configuration.services.albedo.appBundle == null
      then lib.getExe' configuration.services.albedo.package "albedo"
      else "${configuration.services.albedo.appBundle}/Applications/Albedo.app/Contents/MacOS/albedo";
  };
  activationEntries = configuration:
    lib.mapAttrs (_: entry: entry.data) (builtins.intersectAttrs {
        albedoHome = null;
        checkAlbedoHome = null;
        albedoSettings = null;
        checkAlbedoSettings = null;
      }
      configuration.home.activation);
  expectedPath = config:
    lib.makeBinPath (
      [config.home.profileDirectory]
      ++ lib.optional (config.nix.package != null) config.nix.package
      ++ ["/run/current-system/sw"]
    )
    + ":"
    + systemPath;
  systemPath = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
  # Each scenario is evaluated once: its checks and the strings check.nix
  # renders all read that one evaluation, and only those forced strings are
  # kept. An evaluation left reachable from a binding stays in memory until the
  # check ends, and CI evaluates every system's check in one process (OOM).
  # `checked` scenarios also pass checkConfiguration.
  scenarios = {
    webOnly = {
      module = {
        services.albedo.web.enable = true;
        services.albedo.web.package = pkgs.writeShellScriptBin "albedo-web" ''printf '%s\n' "$PATH"'';
      };
      render = c:
        lib.optionalAttrs isLinux {
          source = "${c.xdg.configFile."systemd/user/albedo-web.service".source}";
        };
      checks = evaluated: let
        c = evaluated.config;
      in [
        (c.home.activation ? albedoHome)
        (
          if isLinux
          then !(lib.any (lib.hasPrefix "\"PATH=") c.systemd.user.services.albedo-web.Service.Environment)
          else c.launchd.agents.albedo-web.config.EnvironmentVariables.PATH == expectedPath c
        )
        (
          if isLinux
          then lib.hasSuffix "\"4317\"" (lib.concatStringsSep " " c.systemd.user.services.albedo-web.Service.ExecStart)
          else lib.last c.launchd.agents.albedo-web.config.ProgramArguments == "4317"
        )
        (isLinux || lib.hasPrefix (toString c.services.albedo.web.package) (lib.head c.launchd.agents.albedo-web.config.ProgramArguments))
      ];
    };
    webTailnetHTTPS = {
      module.services.albedo.web = {
        enable = true;
        bindURL = "http://127.0.0.1:4317";
        tailnetHttps = true;
      };
      checks = evaluated: let
        c = evaluated.config;
        # The flag is what albedo web acts on; neither unit would reach the
        # tailnet without it.
        args =
          if isLinux
          then lib.concatStringsSep " " c.systemd.user.services.albedo-web.Service.ExecStart
          else lib.concatStringsSep " " c.launchd.agents.albedo-web.config.ProgramArguments;
      in [
        (lib.hasInfix "--tailnet-https" args)
        (lib.hasInfix "http://127.0.0.1:4317" args)
      ];
    };
    disabled = {
      module = {};
      checks = samePackage;
    };
    disabledSkills = {
      module = {programs.albedo.skills.example = skillDirectory;};
      checks = evaluated: [
        (lib.assertMsg (!(evaluated.config.home.file ? ".albedo/skills/example")) "Skills linked with the client and service disabled")
      ];
    };
    clientSkills = {
      module = {
        programs.albedo = {
          enable = true;
          package = samplePackage;
          skills.example = skillDirectory;
        };
      };
      checks = skillLinked;
      render = configuration: {homeFiles = "${configuration.home-files}";};
    };
    serviceSkills = {
      module = {
        services.albedo = {
          enable = true;
          package = samplePackage;
        };
        programs.albedo.skills.example = skillDirectory;
      };
      checks = skillLinked;
    };
    client = {
      module.programs.albedo.enable = true;
      checks = evaluated: [
        (lib.assertMsg (!(lib.elem self.packages.${system}.albedo-desktop evaluated.config.home.packages)) "The terminal client installed Albedo Desktop by default")
      ];
    };
    desktop = {
      module.programs.albedo = {
        desktop.enable = true;
        skills.example = skillDirectory;
      };
      checks = evaluated: let
        c = evaluated.config;
      in
        skillLinked evaluated
        ++ [
          (lib.assertMsg (lib.elem self.packages.${system}.albedo-desktop c.home.packages) "Albedo Desktop is missing from the profile")
          (lib.assertMsg (!c.programs.albedo.enable && !c.services.albedo.enable && !c.services.albedo.web.enable) "Albedo Desktop enabled the CLI or a login service")
        ];
    };
    service = {
      module = {
        services.albedo.enable = true;
        services.albedo.package = samplePackage;
      };
      checks = evaluated: [
        (lib.assertMsg (evaluated.config.programs.albedo.package == self.packages.${system}.albedo) "Client package does not default to this flake's")
        (lib.assertMsg (!(evaluated.config.services.albedo.package.meta ? mainProgram)) "Sample package has a mainProgram")
      ];
      render = configuration: serviceFiles configuration // {activation = activationEntries configuration;};
    };
    settings = {
      module = settingsModule settings;
      checks = evaluated: [
        (lib.assertMsg (triggers evaluated == triggers (settingsCase settings)) "Equal settings give different restart triggers")
        (lib.assertMsg (triggers evaluated != triggers (settingsCase (settings // {picker.thinking = false;}))) "Changed settings give the same restart triggers")
      ];
      render = configuration: {activation = activationEntries configuration;};
    };
    emptySettings.module = settingsModule {
      config = {};
      picker = {};
    };
    filteredSettings.module = settingsModule (settings // {picker = {};});
    disabledSettings.module = {services.albedo.settings = settings;};
    both = {
      module = {
        home.homeDirectory = lib.mkForce specialHomeDirectory;
        nix.package = pkgs.nix;
        programs.albedo.enable = true;
        programs.albedo.package = samplePackage;
        services.albedo.enable = true;
      };
      checks = samePackage;
      # Only Linux compares this unit with the fixture.
      render = configuration: lib.optionalAttrs isLinux (serviceFiles configuration);
    };
    mcpImport = {
      module = mcpModule {};
      checked = false;
      checks = evaluated: [
        (lib.assertMsg (triggers evaluated != triggers (mcpCase {servers = sharedMcpServers // {everything.command = "uvx";};})) "Changing an imported MCP server does not restart the daemon")
      ];
      render = configuration: {activation = activationEntries configuration;};
    };
    mcpOverride = {
      module = mcpModule {
        settings.extensions = {
          enabled.mcp = false;
          mcp.servers.context7 = {
            type = "stdio";
            command = "replacement";
            env.TOKEN.env = "REPLACEMENT_TOKEN";
          };
        };
      };
      checked = false;
      render = configuration: {activation = activationEntries configuration;};
    };
  };
  runScenario = {
    module,
    checked ? true,
    checks ? _: [],
    render ? _: {},
  }: let
    evaluated = evaluate module;
    rendered = render evaluated.config;
  in
    assert lib.all lib.id (checks evaluated);
      builtins.deepSeq (lib.optional checked (checkConfiguration evaluated)) (builtins.deepSeq rendered rendered);
  pickerOnly = {picker.thinking = true;};
  # Without an effective import the settings documents stay as declared.
  pickerOnlyTriggers = triggers (settingsCase pickerOnly);
  importHasNoEffect = arguments: triggers (mcpCase (arguments // {settings = pickerOnly;})) == pickerOnlyTriggers;
  rejectsMcpServers = servers: !(builtins.tryEval (builtins.deepSeq (mcpCase {inherit servers;}).activationPackage.drvPath true)).success;
  configuredNixAvailable = let
    withNix =
      (evaluate {
        services.albedo.enable = true;
        nix.package = pkgs.nix;
      }).config;
    expectedNixPath = lib.makeBinPath [withNix.home.profileDirectory pkgs.nix "/run/current-system/sw"] + ":" + systemPath;
  in
    isLinux || withNix.launchd.agents.albedo-daemon.config.EnvironmentVariables.PATH == expectedNixPath;
  checkConfiguration = evaluated: let
    configuration = evaluated.config;
    clientEnabled = configuration.programs.albedo.enable;
    serviceEnabled = configuration.services.albedo.enable;
    serviceDeclared =
      if isLinux
      then configuration.systemd.user.services ? albedo
      else configuration.launchd.agents.albedo-daemon.enable or false;
    documents = lib.filterAttrs (_: value: value != {}) configuration.services.albedo.settings;
    managesSettings = serviceEnabled && documents != {};
    expectedTriggers =
      lib.optionals managesSettings (lib.mapAttrsToList
        (name: value: toString ((pkgs.formats.json {}).generate "albedo-${name}.json" value))
        documents)
      ++ lib.optional (serviceEnabled && !isLinux && configuration.home.activation ? albedoAppBundle && configuration.services.albedo.darwinProgramPath == null) (toString configuration.services.albedo.appBundle);
    activationOrder = map (entry: entry.name) (inputs.home-manager.lib.hm.dag.topoSort configuration.home.activation).result;
    position = name:
      lib.lists.findFirstIndex (entry: entry == name)
      (throw "Missing activation entry ${name}")
      activationOrder;
    runsBefore = earlier: later: position earlier < position later;
    nativeActivation =
      if isLinux
      then "reloadSystemd"
      else "setupLaunchAgents";
    settingsOrdered =
      !(configuration.home.activation ? albedoSettings)
      || (runsBefore "checkAlbedoSettings" "writeBoundary"
        && runsBefore "albedoHome" "albedoSettings"
        && runsBefore "linkGeneration" "albedoSettings"
        && runsBefore "albedoSettings" nativeActivation);
    activationOrdered =
      !serviceEnabled
      || (
        runsBefore "checkAlbedoHome" "writeBoundary"
        && runsBefore "writeBoundary" "albedoHome"
        && runsBefore "albedoHome" nativeActivation
      );
  in
    assert lib.assertMsg (lib.all (entry: entry.assertion) configuration.assertions) "Albedo module assertions failed";
    assert lib.assertMsg (lib.elem configuration.programs.albedo.package configuration.home.packages == clientEnabled) "Client enable does not match package installation";
    assert lib.assertMsg (serviceDeclared == serviceEnabled) "Service enable does not match its declaration";
    assert lib.assertMsg (clientEnabled || !serviceEnabled || !(lib.elem configuration.services.albedo.package configuration.home.packages)) "Service-only enable installed a client";
    assert lib.assertMsg ((configuration.home.activation ? albedoSettings)
      == managesSettings
      && (configuration.home.activation ? checkAlbedoSettings) == managesSettings) "Settings activation enable mismatch";
    assert lib.assertMsg (triggers evaluated == expectedTriggers) "Settings restart triggers mismatch";
    assert lib.assertMsg settingsOrdered "Settings activation order changed";
    assert lib.assertMsg activationOrdered "Albedo activation order changed";
      evaluated.activationPackage.drvPath;
  rejectsHome = home: let
    evaluated = evaluate {
      home.homeDirectory = lib.mkForce home;
      services.albedo.enable = true;
    };
    result = builtins.tryEval (builtins.deepSeq evaluated.activationPackage.drvPath true);
  in
    !result.success;
  rejectsSettings = declarations:
    !(builtins.tryEval (builtins.deepSeq (settingsCase declarations).activationPackage.drvPath true)).success;
  # Whether the module accepts these web settings. It asserts on what albedo
  # web refuses, so a refused declaration fails to evaluate.
  webDeclarationAccepted = settings:
    (builtins.tryEval (builtins.deepSeq
      (evaluate {services.albedo.web = {enable = true;} // settings;})
      .activationPackage.drvPath
      true))
    .success;
  invalidHomes = ["/tmp/invalid\nhome"] ++ lib.optional (!isLinux) "/tmp/invalid{home}";
  pathOverrideWorks = let
    pathOverride = evaluate (lib.mkMerge [
      {services.albedo.enable = true;}
      (lib.mkIf isLinux {systemd.user.sessionVariables.PATH = customPath;})
      (lib.mkIf (!isLinux) {
        launchd.agents.albedo-daemon.config.EnvironmentVariables.PATH = lib.mkForce customPath;
      })
    ]);
  in
    if isLinux
    then lib.elem "\"PATH=${customPath}\"" pathOverride.config.systemd.user.services.${serviceName}.Service.Environment
    else pathOverride.config.launchd.agents.albedo-daemon.config.EnvironmentVariables.PATH == customPath;
  daemonProgramWorks = let
    evaluated = evaluate {services.albedo.enable = true;};
    program = evaluated.config.services.albedo.daemonProgram;
    stable = "/Applications/Nix Apps/Albedo.app/Contents/MacOS/albedo";
    unbundled = evaluate {
      services.albedo.enable = true;
      services.albedo.appBundle = null;
    };
    noCopyApps = evaluate {
      services.albedo.enable = true;
      targets.darwin.copyApps.enable = false;
    };
    optOut =
      (evaluate {
        services.albedo.enable = true;
        services.albedo.installAppBundle = false;
      }).config;
    customDirectory =
      (evaluate {
        services.albedo.enable = true;
        targets.darwin.copyApps.directory = "Applications/Custom Apps";
      }).config;
    overridden = evaluate {
      services.albedo.enable = true;
      services.albedo.darwinProgramPath = lib.mkIf (!isLinux) stable;
    };
    alternatePackage = evaluate {
      services.albedo.enable = true;
      services.albedo.package = samplePackage;
    };
    signed = evaluate {
      services.albedo.enable = true;
      services.albedo.package = samplePackage;
      services.albedo.darwinSigningIdentity = lib.mkIf (!isLinux) "Albedo Local Signing";
    };
    signedWithoutCopyApps = evaluate {
      services.albedo.enable = true;
      services.albedo.installAppBundle = false;
      services.albedo.darwinSigningIdentity = "Albedo Local Signing";
    };
    rejectsInvalidSigning = !(builtins.tryEval (builtins.deepSeq signedWithoutCopyApps.activationPackage.drvPath true)).success;
  in
    if isLinux
    then lib.hasSuffix "/bin/albedo" program && rejectsInvalidSigning
    else
      (lib.hasSuffix "/Home Manager Apps/Albedo.app/Contents/MacOS/albedo" program
        && lib.hasPrefix evaluated.config.home.homeDirectory program
        && lib.elem evaluated.config.services.albedo.appBundle evaluated.config.home.packages
        && evaluated.config.services.albedo.appBundle == alternatePackage.config.services.albedo.appBundle
        && evaluated.config.launchd.agents.albedo-daemon.config.EnvironmentVariables.ALBEDO_BIN == lib.getExe' evaluated.config.services.albedo.package "albedo"
        && alternatePackage.config.launchd.agents.albedo-daemon.config.EnvironmentVariables.ALBEDO_BIN == lib.getExe' samplePackage "albedo"
        && lib.hasInfix "Albedo Local Signing" signed.config.home.activation.albedoAppBundle.data
        && rejectsInvalidSigning
        && lib.elem "copyApps" evaluated.config.home.activation.albedoAppBundle.after
        && lib.elem "setupLaunchAgents" evaluated.config.home.activation.albedoAppBundle.before
        && !(lib.elem (toString overridden.config.services.albedo.appBundle) (triggers overridden))
        && customDirectory.services.albedo.daemonProgram == "${customDirectory.home.homeDirectory}/Applications/Custom Apps/Albedo.app/Contents/MacOS/albedo"
        && optOut.services.albedo.daemonProgram == "${optOut.services.albedo.appBundle}/Applications/Albedo.app/Contents/MacOS/albedo"
        && !(lib.elem optOut.services.albedo.appBundle optOut.home.packages)
        && noCopyApps.config.services.albedo.daemonProgram == "${noCopyApps.config.services.albedo.appBundle}/Applications/Albedo.app/Contents/MacOS/albedo"
        && unbundled.config.services.albedo.daemonProgram == lib.getExe' unbundled.config.services.albedo.package "albedo"
        && !(unbundled.config.launchd.agents.albedo-daemon.config.EnvironmentVariables ? ALBEDO_BIN)
        && overridden.config.services.albedo.daemonProgram == stable);
in
  assert lib.assertMsg (lib.all rejectsHome invalidHomes) "Unsupported home path was accepted";
  assert lib.assertMsg (lib.all rejectsSettings [{sessions.value = true;} {config = 1;} {config = [];}]) "Invalid settings accepted";
  assert lib.assertMsg pathOverrideWorks "Native service PATH override was ignored";
  assert lib.assertMsg daemonProgramWorks "The daemon did not run its application bundle";
  assert lib.assertMsg (lib.all importHasNoEffect [{integration = {};} {sharedEnabled = false;} {servers = {};}]) "An inactive MCP import changed settings";
  assert lib.assertMsg (lib.all webDeclarationAccepted [
    {tailnetHttps = true;}
    {
      tailnetHttps = true;
      bindURL = "http://localhost:4317";
    }
    {
      tailnetHttps = true;
      bindURL = "http://127.0.0.1:4317";
    }
    {
      tailnetHttps = true;
      bindURL = "http://0.0.0.0:4317";
    }
  ]) "A --tailnet-https declaration albedo web accepts was refused";
  assert lib.assertMsg (lib.all (settings: !webDeclarationAccepted settings) [
    {
      tailnetHttps = true;
      bindURL = "http://192.168.1.5:4317";
    }
    {
      tailnetHttps = true;
      bindURL = "http://localhost:0";
    }
    {
      tailnetHttps = true;
      allowedNetworks = [];
    }
  ]) "A --tailnet-https declaration albedo web refuses was accepted";
  assert lib.assertMsg (lib.all rejectsMcpServers [
    {"bad name".command = "server";}
    {
      events = {
        url = "https://example.com/sse";
        type = "sse";
      };
    }
    {
      embedded = {
        url = "https://example.com/mcp";
        headers.Authorization = "Bearer {env:TOKEN} extra";
      };
    }
    {
      conflicting = {
        url = "https://example.com/mcp";
        headers.Authorization = "Bearer {env:ONE}";
        bearerTokenEnvVar = "TWO";
      };
    }
  ]) "Unsupported MCP import accepted";
  assert lib.assertMsg configuredNixAvailable "Configured Nix package is missing from the service PATH"; let
    rendered = lib.mapAttrs (_: runScenario) scenarios;
  in
    builtins.deepSeq rendered {
      inherit rendered homeDirectory specialHomeDirectory serviceName skillDirectory;
      passed = true;
    }
