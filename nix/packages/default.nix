{inputs, ...}: {
  perSystem = {
    config,
    pkgs,
    buildGoApplication,
    albedoCodegen,
    ...
  }: let
    chrome-headless-shell = pkgs.callPackage ./chrome-headless-shell.nix {};
    complexipy = pkgs.callPackage ./complexipy.nix {};
    onnxruntime = pkgs.callPackage ./onnxruntime.nix {};
    model = pkgs.callPackage ./model.nix {inherit onnxruntime;};
    render = pkgs.callPackage ./render.nix {};
    render-remote = pkgs.callPackage ./render-remote.nix {inherit render;};
    irohWeb = pkgs.callPackage ./iroh.nix {browser = true;};
    usageCore = pkgs.callPackage ./usage-core.nix {src = inputs.usage-core;};
    tg = pkgs.callPackage "${inputs.tg}/nix/tg.nix" {};
    daemon = config.packages.albedo-daemon;
    web = pkgs.callPackage ./web.nix {
      inherit irohWeb;
      inherit (albedoCodegen) webDigest;
    };
    tui = pkgs.callPackage ./tui.nix {
      inherit buildGoApplication;
      inherit (albedoCodegen) goProtocol;
    };
    mkServer = daemon: tui:
      pkgs.symlinkJoin {
        name = "albedo-server-${daemon.version}";
        paths = [daemon];
        nativeBuildInputs = [pkgs.makeBinaryWrapper];
        postBuild = ''
          makeBinaryWrapper ${tui}/libexec/albedo/albedo-server $out/bin/albedo-server \
            --set-default ALBEDO_DAEMON ${daemon}/bin/albedo-daemon
        '';
        meta = daemon.meta // {mainProgram = "albedo-server";};
      };
    albedo = pkgs.callPackage ./albedo.nix {
      inherit tui web render usageCore mkServer;
      baseDaemon = daemon;
      inherit (daemon) extensions;
    };
    goModLockSrc = pkgs.lib.fileset.toSource {
      root = ../..;
      fileset = pkgs.lib.fileset.unions [
        ../../cli/go.mod
        ../../cli/gomod2nix.toml
        ../../cli/tools/apigen/go.mod
        ../../cli/tools/apigen/gomod2nix.toml
        ../../test/checks/gomod2nix_lock.py
        ../../test/subproc.py
      ];
    };
    goModLockCheck =
      pkgs.runCommand "albedo-go-gomod2nix-lock" {
        nativeBuildInputs = [pkgs.go_1_27 pkgs.python315];
      } ''
        python3 ${goModLockSrc}/test/checks/gomod2nix_lock.py ${goModLockSrc}/cli
        python3 ${goModLockSrc}/test/checks/gomod2nix_lock.py ${goModLockSrc}/cli/tools/apigen
        touch "$out"
      '';
    goLintSrc = pkgs.lib.fileset.toSource {
      root = ../..;
      fileset = pkgs.lib.fileset.unions [
        ../../cli/go.mod
        ../../cli/go.sum
        ../../cli/.golangci.yml
        ../../cli/cmd
        ../../cli/internal
        ../../cli/test
        ../../cli/third_party
        ../../test/checks/go_deadcode.py
        ../../test/checks/go_gosec_codes.py
        ../../test/subproc.py
      ];
    };
    goLintCheck =
      pkgs.runCommand "albedo-go-lint" {
        nativeBuildInputs = [pkgs.go_1_27 pkgs.golangci-lint pkgs.python315];
      } ''
        export HOME=$(mktemp -d)
        export GOCACHE="$HOME/go-build"
        export GOLANGCI_LINT_CACHE="$HOME/golangci-lint"
        export CGO_ENABLED=0
        export GOTOOLCHAIN=local
        export GO_NO_VENDOR_CHECKS=1
        export GOFLAGS="-mod=vendor"
        cp -r ${goLintSrc}/cli src
        chmod -R u+w src
        cp -R ${albedoCodegen.goProtocol}/. src/internal/daemon/protocol/
        ln -s ${tui.vendorEnv} src/vendor
        cd src
        python3 ${goLintSrc}/test/checks/go_gosec_codes.py .
        golangci-lint run ./internal/... ./cmd/... ./test/...
        go vet ./...
        touch "$out"
      '';
    goDeadcodeCheck =
      pkgs.runCommand "albedo-go-deadcode" {
        nativeBuildInputs = [pkgs.go_1_27 pkgs.gotools pkgs.python315];
      } ''
        export HOME=$(mktemp -d)
        export GOCACHE="$HOME/go-build"
        export CGO_ENABLED=0
        export GOTOOLCHAIN=local
        export GO_NO_VENDOR_CHECKS=1
        export GOFLAGS="-mod=vendor"
        cp -r ${goLintSrc}/cli src
        chmod -R u+w src
        cp -R ${albedoCodegen.goProtocol}/. src/internal/daemon/protocol/
        ln -s ${tui.vendorEnv} src/vendor
        cd src
        # Every supported platform, so a helper only another one calls stays.
        python3 ${goLintSrc}/test/checks/go_deadcode.py "$PWD"
        touch "$out"
      '';
  in {
    packages =
      {
        inherit chrome-headless-shell complexipy model onnxruntime render render-remote usageCore albedo tg daemon;
        deslop-please = pkgs.callPackage ./deslop-please.nix {};
        inherit (albedoCodegen) gleam-openapi;
        albedo-apigen = albedoCodegen.apigen;
        albedo-client = tui;
        albedo-server = mkServer daemon tui;
        albedo-web = web;
        albedo-desktop = pkgs.callPackage ./desktop.nix {inherit web;};
        default = albedo;
      }
      // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
        albedo-app = pkgs.callPackage ./albedo-app.nix {};
      };
    checks = {
      minimal-daemon =
        pkgs.runCommand "albedo-minimal-daemon" {
          daemon = daemon.override {extensions = [];};
        } ''
          apps="$daemon/lib/albedo"
          priv="$apps/albedo/priv"
          test -f "$priv/python/albedo_kernel.py"
          test ! -e "$priv/python/albedo_plugins"
          test ! -e "$priv/python/bindings"
          test -z "$(find "$apps" -maxdepth 1 -name 'albedo_ext_*' -print)"
          for app in albedo_{anthropic,gemini,jwt,lcm,models_dev,opencode,questions,rolling} aws_{event_stream,sigv4}; do
            test ! -e "$apps/$app"
          done
          if grep -Eq 'chrome-headless-shell|ALBEDO_PHOTON_DEPS' "$daemon/bin/albedo-daemon"; then
            echo "Minimal daemon references an extension's runtime" >&2
            exit 1
          fi
          touch "$out"
        '';
      go-gomod2nix-lock = goModLockCheck;
      go-lint = goLintCheck;
      go-deadcode = goDeadcodeCheck;
    };
  };
}
