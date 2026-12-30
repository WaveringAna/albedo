_: {
  perSystem = {
    config,
    lib,
    pkgs,
    beamPackages,
    gleam,
    gomod2nix,
    ...
  }: let
    acpTck = pkgs.python3Packages.buildPythonApplication {
      pname = "acp-tck";
      version = "0.5.0";
      pyproject = true;
      src = pkgs.fetchFromGitHub {
        owner = "agentclientprotocol";
        repo = "acp-tck";
        rev = "7c71c4d1af0994e73bdc100c9f7f6b98f2319cda";
        hash = "sha256-DoZ+g5XDKKyb0zPzL2qvuFIC8W36Ieb3P30kWV4UuEs=";
      };
      buildPhase = ''
        mkdir -p dist
        ${pkgs.uv}/bin/uv build-backend build-wheel dist
      '';
      dependencies = with pkgs.python3Packages; [jsonschema pytest];
    };
    # Only its executable, which wraps its own dependencies: as a Python
    # package the shell would put them on PYTHONPATH, ahead of the locked
    # kernel test environment's (python/uv.lock).
    acpTckBin = pkgs.runCommand "acp-tck-bin" {} ''
      mkdir -p $out/bin
      ln -s ${acpTck}/bin/acp-tck $out/bin/acp-tck
    '';
    # Its executable only, for the same reason.
    preCommitBin = pkgs.runCommand "pre-commit-bin" {} ''
      mkdir -p $out/bin
      ln -s ${pkgs.pre-commit}/bin/pre-commit $out/bin/pre-commit
    '';
    rebar3 = beamPackages.rebar3WithPlugins {plugins = [beamPackages.pc];};
    photonFixtureModules = "${pkgs.importNpmLock.buildNodeModules {
      npmRoot = ../e2e/fixtures/photon;
      inherit (pkgs) nodejs;
    }}/node_modules";
    # Expose the venv executables without adding either venv's site-packages
    # to PYTHONPATH in every Python process launched from the shell.
    kernelPathHook = ''
      export PATH="${config.packages.albedo-kernel-python-test}/bin:${config.packages.albedo-kernel-python}/bin:$PATH"
      export ALBEDO_KERNEL_PYTHON="''${ALBEDO_KERNEL_PYTHON:-${config.packages.albedo-kernel-python}/bin/python3}"
    '';
    # gleam fetches git dependencies under build/packages. A git command there
    # that finds no repository of its own walks up to this checkout's .git,
    # which every worktree shares, and once rewrote its origin and core.bare.
    # Git stops looking at build/.
    gitCeilingHook = ''
      if top="$(git rev-parse --show-toplevel 2>/dev/null)"; then
        export GIT_CEILING_DIRECTORIES="$top/apps/albedo/build''${GIT_CEILING_DIRECTORIES:+:$GIT_CEILING_DIRECTORIES}"
      fi
    '';
    runtimeShellHook = kernelPathHook + gitCeilingHook;
    codegenHook = ''
      if top="$(git rev-parse --show-toplevel 2>/dev/null)" && [ -x "$top/scripts/codegen.sh" ]; then
        "$top/scripts/codegen.sh"
      fi
    '';
    # run_shims.py recognizes this directory and header and removes the
    # wrapper before jobs install their own cargo shim (or opt out of mbx).
    devCargo = pkgs.writeTextFile {
      name = "albedo-dev-cargo";
      destination = "/shims/mbx/cargo";
      executable = true;
      text = ''
        #!/bin/sh
        # albedo's cargo: keep mbx on the shell's pinned toolchain.
        export CARGO=${pkgs.cargo}/bin/cargo
        # An interactive shell may have put the upstream shim first again.
        if [ -n "''${MBX_CARGO_SHIM_DEPTH:-}" ] || [ ! -x "''${ALBEDO_MBX_SHIM:-}" ]; then
          exec "$CARGO" "$@"
        fi
        exec "$ALBEDO_MBX_SHIM" "$@"
      '';
    };
    mbxHook = ''
      # Resolve profile symlinks to find the optional shim shipped by mbx.
      if mbxBin="$(type -P mbx)" && mbxBin="$(realpath "$mbxBin")"; then
        mbxDir="''${mbxBin%/bin/mbx}/libexec/mbx"
        if [[ -f "$mbxDir/cargo" && -x "$mbxDir/cargo" ]]; then
          export ALBEDO_MBX_SHIM="$mbxDir/cargo"
          mbxPath=":$PATH:"
          for mbxEntry in "$mbxDir" ${devCargo}/shims/mbx; do
            while [[ "$mbxPath" == *":$mbxEntry:"* ]]; do
              mbxPath="''${mbxPath/":$mbxEntry:"/:}"
            done
          done
          export PATH="${devCargo}/shims/mbx''${mbxPath%:}"
        fi
      fi
      unset mbxBin mbxDir mbxPath mbxEntry
    '';
    rustPackages = with pkgs; [
      cargo
      rustc
      lld
      llvmPackages.clang-unwrapped
      llvmPackages.llvm
    ];
    gleamPackages = [
      gleam
      beamPackages.erlang
      rebar3
    ];
    commonRuntimeEnv = {
      # The native calendar fixture needs named zones even without system zone data.
      TZDIR = "${pkgs.tzdata}/share/zoneinfo";
      ALBEDO_PHOTON_DEPS = "${config.packages.albedo-photon-python}/lib/python3.15/site-packages";
    };
    # The tests in native/model load it.
    onnxruntimeEnv.ALBEDO_ONNXRUNTIME_LIB = "${config.packages.onnxruntime}/lib/${config.packages.onnxruntime.library}";
  in {
    devShells = {
      default = pkgs.mkShell (commonRuntimeEnv
        // onnxruntimeEnv
        // {
          UV_TEST_WHEELS = config.packages.albedo-kernel-python.testWheels;
          # test/manual/iroh-pairing drives a browser with it.
          PLAYWRIGHT_MODULE = "${pkgs.playwright-driver}";
          ALBEDO_PHOTON_FIXTURE_MODULES = photonFixtureModules;
          ALBEDO_PHOTON_TEST_PYTHON = "${config.packages.albedo-photon-python-test}/bin/python3";
          packages =
            (with pkgs; [
              go_1_27
              golangci-lint
              gotools
              (gopls.override {buildGoLatestModule = buildGo127Module;})
              uv
              python315
              cocogitto
              # Apple's git stub fails under the DEVELOPER_DIR this shell sets.
              git
              ruff
              nodejs
              ripgrep
              direnv
              jujutsu
              # test/reference-daemon.sh locks its build cache; macOS has no flock.
              flock
            ])
            ++ rustPackages
            ++ gleamPackages
            ++ [
              acpTckBin
              preCommitBin
              gomod2nix
              config.packages.albedo-apigen
              config.packages.albedo-lint
              config.packages.chrome-headless-shell
              config.packages.complexipy
              config.packages.deslop-please
              config.packages.gleam-openapi
              config.packages.tg
              (pkgs.callPackage ./packages/wasm-bindgen-cli.nix {})
            ]
            ++ lib.attrValues config.treefmt.build.programs;
          shellHook = runtimeShellHook + mbxHook + codegenHook;
        });

      # Minimal CI shell for checks.yml (`test/quick.sh hygiene`). Pre-binds
      # treefmt and albedo-lint so hygiene skips nested flake evaluations.
      ci-checks = pkgs.mkShell {
        ALBEDO_TREEFMT = "${config.treefmt.build.wrapper}/bin/treefmt";
        ALBEDO_LINT_BIN = "${config.packages.albedo-lint}/bin/albedo-lint";
        ALBEDO_APIGEN_BIN = "${config.packages.albedo-apigen}/bin/albedo-apigen";
        packages =
          (with pkgs; [
            go_1_27
            golangci-lint
            gotools
            uv
            ripgrep
            python315
            cocogitto
            flock
          ])
          ++ [
            gleam
            config.packages.albedo-apigen
            config.packages.albedo-lint
            config.packages.complexipy
            config.packages.deslop-please
            config.packages.gleam-openapi
            config.treefmt.build.wrapper
          ]
          ++ lib.attrValues config.treefmt.build.programs;
        shellHook = ''
          export PATH="${config.packages.albedo-kernel-python-test}/bin:$PATH"
        '';
      };

      # Minimal CI shell for tests.yml (`compliance` + `units`). Pre-binds
      # albedo-lint and albedo-marmot to avoid nested flake evaluations.
      ci-tests = pkgs.mkShell (commonRuntimeEnv
        // onnxruntimeEnv
        // {
          UV_TEST_WHEELS = config.packages.albedo-kernel-python.testWheels;
          PLAYWRIGHT_MODULE = "${pkgs.playwright-driver}";
          ALBEDO_PHOTON_FIXTURE_MODULES = photonFixtureModules;
          ALBEDO_PHOTON_TEST_PYTHON = "${config.packages.albedo-photon-python-test}/bin/python3";
          ALBEDO_LINT_BIN = "${config.packages.albedo-lint}/bin/albedo-lint";
          ALBEDO_MARMOT_BIN = "${config.packages.albedo-marmot}/bin/albedo-marmot";
          ALBEDO_APIGEN_BIN = "${config.packages.albedo-apigen}/bin/albedo-apigen";
          packages =
            (with pkgs; [
              go_1_27
              uv
              python315
              ruff
              nodejs
              ripgrep
              jujutsu
              flock
            ])
            ++ rustPackages
            ++ gleamPackages
            ++ [
              config.packages.albedo-apigen
              config.packages.albedo-lint
              config.packages.albedo-marmot
              config.packages.chrome-headless-shell
              config.packages.gleam-openapi
            ];
          shellHook = runtimeShellHook;
        });

      # Minimal CI shell for e2e.yml (`./test.sh --full e2e`).
      ci-e2e = pkgs.mkShell (commonRuntimeEnv
        // {
          UV_TEST_WHEELS = config.packages.albedo-kernel-python.testWheels;
          ALBEDO_PHOTON_FIXTURE_MODULES = photonFixtureModules;
          ALBEDO_APIGEN_BIN = "${config.packages.albedo-apigen}/bin/albedo-apigen";
          packages =
            (with pkgs; [
              go_1_27
              uv
              python315
              nodejs
              ripgrep
              jujutsu
              flock
            ])
            ++ rustPackages
            ++ gleamPackages
            ++ [
              acpTckBin
              config.packages.albedo-apigen
              config.packages.chrome-headless-shell
              config.packages.gleam-openapi
            ];
          shellHook = runtimeShellHook;
        });

      # Minimal CI shell for perf.yml (bonsai replay gate and report).
      ci-perf = pkgs.mkShell (commonRuntimeEnv
        // {
          ALBEDO_APIGEN_BIN = "${config.packages.albedo-apigen}/bin/albedo-apigen";
          packages =
            (with pkgs; [
              go_1_27
              python315
              nodejs
              ripgrep
              flock
            ])
            ++ gleamPackages
            ++ [
              config.packages.albedo-apigen
              config.packages.gleam-openapi
            ];
          shellHook = runtimeShellHook;
        });

      # Minimal CI shell for web-tests.yml (the web client's suites) and
      # perf-web.yml (browser performance budgets).
      ci-web = pkgs.mkShell (commonRuntimeEnv
        // {
          PLAYWRIGHT_MODULE = "${pkgs.playwright-driver}";
          ALBEDO_APIGEN_BIN = "${config.packages.albedo-apigen}/bin/albedo-apigen";
          packages =
            (with pkgs; [
              go_1_27
              python315
              nodejs
              ripgrep
              flock
            ])
            ++ gleamPackages
            ++ [
              config.packages.albedo-apigen
              config.packages.chrome-headless-shell
              config.packages.gleam-openapi
            ];
          shellHook = runtimeShellHook;
        });
    };
  };
}
