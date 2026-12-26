# Release

[The release workflow](../.tangled/workflows/release.yml) builds Linux x86_64
artifacts for `v*` tags and manual runs. It smoke-tests the artifacts and
uploads only tag builds.

## What is built

[release/build.sh](../release/build.sh) accepts an optional version, defaults to
`git describe`, and runs [inside.sh](../release/inside.sh) in an Ubuntu 22.04
container. Output goes to `build/release/<version>/`. The script selects Podman
or Docker and uses `ALBEDO_RELEASE_CACHE` for its cache when set.

### Bundled runtimes and pairing

The build bundles these components into the shipment:

- The locked [kernel project](../python/pyproject.toml), whose dependencies are
  installed into the bundled CPython before sealing the shipment.
- The [Photon transport](../extensions/photon/README.md), packaged with its
  private [Python dependency group](../python/pyproject.toml).
- `albedo-iroh`, built for musl and installed beside the daemon launcher. Read
  [Pairing process](../docs/daemon-lifecycle.md#pairing-process) for what the
  process does.

Before the web build, the release build compiles the browser bindings with
[`build-web.sh`](../native/iroh/build-web.sh). That script uses the
`wasm32-unknown-unknown` target from the same Rust toolchain, along with clang
and `llvm-ar` from the container, and installs `wasm-bindgen-cli` with
`cargo install` at the `wasm-bindgen` version in the crate's `Cargo.lock`.

The web build then runs with `ALBEDO_IROH_WEB` set. In that mode,
[Vite](../web/vite.config.ts) fails when the bindings are missing instead of
falling back to the stub that cannot pair. The build also checks that the
pairing WebAssembly reaches the shipment's `web/assets` directory.

### Package formats and web service restarts

The build produces an AppImage along with deb, rpm, and Arch packages.
[The package launcher](../release/packages/albedo) supplies daemon and web
paths, [AppRun](../release/appimage/AppRun) sets up the AppImage environment,
and the [daemon launcher](../release/albedo-daemon) runs the bundled shipment.

The deb, rpm, and Arch packages run
[restart-web.sh](../release/packages/restart-web.sh) after install and upgrade
(deb `postinst`, rpm `%post`, and Arch `post_install` and `post_upgrade`). For
each user with a running user service manager, the script lists active
`albedo-web.service` and `systems.albedo.web-*.service` units and reads the
program each loaded definition starts. It reads `ExecStart` as JSON through
`busctl --user --json=short` because `systemctl show` prints it as text that
does not quote a path containing `;`. That lookup requires systemd 240 or later
and the user's session bus, so the script skips any manager without them and any
unit whose definition starts more than one command.

The script runs `systemctl --user try-restart` only on units whose program is
one of this package's executables, so service gateways run the new `albedo-web`.
Those executables are the `/usr/bin` launchers, `/usr/lib/albedo/bin/albedo`,
and `albedo-web` from [nfpm.yaml](../release/packages/nfpm.yaml).
[`LoadedStartsThisInstallation`](../cli/internal/platform/loginservice/web.go)
applies the same rule in the CLI by reading the loaded `ExecStart` through
`busctl`. When `busctl` cannot respond for a loaded unit, the CLI does not
restart it. The CLI skips the `busctl` read only when `systemctl show` reports
`LoadState` as `not-found` or `stub`, because starting the unit then reads the
unit file. Any other `LoadState`, or a missing state, blocks the restart.

A Home Manager unit runs its own Nix store path, and Home Manager restarts it on
a switch. The hook skips Home Manager units, units from another installation,
and any unit whose program it cannot read. It ignores every failure so a package
transaction never fails because of it.
[`restart_web_test.py`](../test/harness/daemon/restart_web_test.py) tests the
script against a fake `systemctl`. Detached gateways and the AppImage have no
hook, so the next `albedo web` replaces a gateway from another build. See
[web gateway](web.md#server-and-authentication).

## Nix packages

[The daemon module](../apps/albedo/package.nix) selects its explicit
[shipment builder](../apps/albedo/shipment.nix). It materializes the top-level
Python tree and selects the interpreter built by [uv2nix](../python/package.nix)
from the [kernel lockfile](../python/uv.lock). It installs renderer and usage
helpers, sets the private Photon dependency directory, includes `albedo-iroh`
under `libexec/albedo`, and seals the shipment after fixup. The
[Home Manager](../nix/home-manager/module.nix) web unit and agent run
`albedo-web` by store path, so switching to another package changes the unit and
triggers an activation restart of the gateway.

The shipment also carries static Linux `albedo-render` binaries that
[remote kernels](../docs/remote-kernels.md#what-the-host-needs) stage over SSH.
[Their package](../nix/packages/render-remote.nix) cross-compiles both
architectures on every host with the official Rust toolchain, its published musl
standard libraries, and Zig as the C compiler and linker. When a nixpkgs update
changes the Rust version, the build stops on a hash mismatch. Copy the printed
hashes into `stdHashes`. Do not cross-compile with `pkgsCross` or `pkgsStatic`,
because installs would then build GCC and rustc from source. The
[cross-tools check](testing.md#choose-checks) rejects them.

[The lint module](../tools/lint/package.nix) selects its own executable
shipment. [The client package](../nix/packages/tui.nix) builds the Go
executables with `gomod2nix` from [cli/gomod2nix.toml](../cli/gomod2nix.toml).
The public `default`, `albedo`, `albedo-server`, `daemon`, client, and web
outputs retain their names, and [default.nix](../default.nix) exposes the same
flake outputs through flake-compat.

[The Nix workflow](../.tangled/workflows/nix.yml) evaluates every system and the
compatibility entrypoint, runs package checks, and builds Albedo, the Linux
desktop app (`albedo-desktop`), lint, and representative production libraries.
It also builds the web client as a static site. See
[workspace Nix builds](workspace-packages.md#nix) for shared package ownership
and source selection.

## Testing

[release/smoke.sh](../release/smoke.sh) installs an artifact in a container and
verifies the installed build:

- runs the CLI, starts a daemon, and lists sessions
- confirms that the packaged Python can serialize and restore a function with
  `dill`
- loads the packaged Photon helper and Python dependencies without connecting to
  a server
- lists paired browsers
- runs the bundled `albedo-iroh` on its usage path without enabling pairing
- confirms that the shipped web client contains the pairing WebAssembly
- stops the daemon after the checks finish

When adding a native kernel dependency, exercise it from the installed artifact
so missing shared libraries fail the smoke test. The workflow names the
container images used for each format. See [testing](testing.md) for general
test execution.

## Storage

[release/upload.sh](../release/upload.sh) uploads artifacts and checksums for
the tag. The workflow skips that step for manual runs. Bucket policy and
deployed infrastructure are outside this repository's evidence.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
