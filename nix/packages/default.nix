{inputs, ...}: {
  perSystem = {
    config,
    pkgs,
    buildGoApplication,
    ...
  }: let
    chrome-headless-shell = pkgs.callPackage ./chrome-headless-shell.nix {};
    complexipy = pkgs.callPackage ./complexipy.nix {};
    render = pkgs.callPackage ./render.nix {};
    # Both remote binaries cross-compile from the build platform: a native
    # x86_64 set would pin its derivations to x86_64-linux, which an
    # aarch64 builder cannot build.
    renderRemote = let
      static = set: set.pkgsStatic.callPackage ./render.nix {};
    in {
      x86_64 = static pkgs.pkgsCross.musl64;
      aarch64 = static pkgs.pkgsCross.aarch64-multiplatform-musl;
    };
    renderRemoteDir = pkgs.runCommand "albedo-render-remote" {} ''
      mkdir -p $out/linux-x86_64 $out/linux-aarch64
      ln -s ${renderRemote.x86_64}/bin/albedo-render $out/linux-x86_64/albedo-render
      ln -s ${renderRemote.aarch64}/bin/albedo-render $out/linux-aarch64/albedo-render
    '';
    irohWeb = pkgs.callPackage ./iroh.nix {browser = true;};
    usageCore = pkgs.callPackage ./usage-core.nix {src = inputs.usage-core;};
    tg = pkgs.callPackage "${inputs.tg}/nix/tg.nix" {};
    daemon = config.packages.albedo-daemon;
    web = pkgs.callPackage ./web.nix {inherit irohWeb;};
    tui = pkgs.callPackage ./tui.nix {inherit buildGoApplication;};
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
        ../../test/checks/gomod2nix_lock.py
        ../../test/subproc.py
      ];
    };
    goModLockCheck =
      pkgs.runCommand "albedo-go-gomod2nix-lock" {
        nativeBuildInputs = [pkgs.go_1_27 pkgs.python315];
      } ''
        python3 ${goModLockSrc}/test/checks/gomod2nix_lock.py ${goModLockSrc}/cli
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
        ../../test/checks/go_gosec_codes.py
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
        ln -s ${tui.vendorEnv} src/vendor
        cd src
        python3 ${goLintSrc}/test/checks/go_gosec_codes.py .
        golangci-lint run ./internal/... ./cmd/... ./test/...
        go vet ./...
        touch "$out"
      '';
    goDeadcodeCheck =
      pkgs.runCommand "albedo-go-deadcode" {
        nativeBuildInputs = [pkgs.go_1_27 pkgs.gotools];
      } ''
        export HOME=$(mktemp -d)
        export GOCACHE="$HOME/go-build"
        export CGO_ENABLED=0
        export GOTOOLCHAIN=local
        export GO_NO_VENDOR_CHECKS=1
        export GOFLAGS="-mod=vendor"
        cp -r ${goLintSrc}/cli src
        chmod -R u+w src
        ln -s ${tui.vendorEnv} src/vendor
        cd src
        findings=$(deadcode -test ./internal/... ./cmd/...)
        if [ -n "$findings" ]; then
          printf '%s\n' "$findings" >&2
          exit 1
        fi
        touch "$out"
      '';
  in {
    packages =
      {
        inherit chrome-headless-shell complexipy render usageCore albedo tg daemon;
        render-remote = renderRemoteDir;
        deslop-please = pkgs.callPackage ./deslop-please.nix {};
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
