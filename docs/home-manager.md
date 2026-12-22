# Manage Albedo with home-manager

Use the [Albedo module](../nix/home-manager/module.nix) to declare the client,
daemon service, and selected settings. Read
[daemon service ownership](daemon-lifecycle.md#daemon-service) before replacing
a CLI-installed service.

Add Albedo to your flake inputs, then import its home-manager module:

```nix
{
	imports = [ inputs.albedo.homeModules.default ];
	programs.albedo.enable = true;
	services.albedo.enable = true;
}
```

`programs.albedo.enable` adds the terminal client to your profile.
`services.albedo.enable` declares `albedo.service` on Linux or the
`systems.albedo.daemon` login agent on macOS. The two enable options are
independent. A service alone does not add the client to PATH.

`programs.albedo.package` defaults to this flake's joined `albedo` package.
`services.albedo.package` defaults to `programs.albedo.package`. To choose a
separate daemon package, set `services.albedo.package`. That package must
provide `bin/albedo daemon --serve`, including its daemon runtime. No package
metadata is required. Ambient `ALBEDO_DAEMON` overrides can still affect
packaged startup.

The service uses `${home.homeDirectory}/.albedo`. Set `home.homeDirectory` to
the exact value of `$HOME` without a trailing slash, because equivalent
symlinked paths still fail the daemon-home identity check. On Linux, the CLI's
`XDG_CONFIG_HOME` must match home-manager's `xdg.configHome`. If
`XDG_CONFIG_HOME` is unset, the CLI uses `$HOME/.config`.

Setting `ALBEDO_HOME` for the CLI selects a different daemon home and service
name. That override does not change this module's
`${home.homeDirectory}/.albedo` declaration. The module creates a missing daemon
directory with mode 0700, preserves an existing directory, and keeps data when
you disable the service.

## Install the desktop app

On Linux or Apple Silicon macOS, enable the app in your home configuration.

```nix
programs.albedo.desktop.enable = true;
```

After activation, open **Albedo Desktop** or run `albedo-desktop`.
[Pair with another computer or open a running local gateway](web.md#open-the-desktop-app).
The desktop app runs independently of the terminal client and login services. It
defaults to off. Set `programs.albedo.desktop.package` to override this flake's
`albedo-desktop` package.

## Build with extra extensions

Override the package's `extensions` argument with the complete list to install.
The service inherits `programs.albedo.package` by default. For example, keep the
bundled packages except Discord and add a packaged notes extension:

```nix
{ inputs, pkgs, ... }:
let
  system = pkgs.stdenv.hostPlatform.system;
  packages = inputs.albedo.packages.${system};
in {
  programs.albedo.package = packages.albedo.override (old: {
    extensions = builtins.filter (p: p != packages.albedo_ext_discord) old.extensions
      ++ [ inputs.my-notes.packages.${system}.default ];
  });
  services.albedo.settings.extensions.enabled.my_notes = true;
}
```

Use the same override outside Home Manager. For a minimal build, set
`extensions = [];`. The Python harness is always installed. See the
[extension package contract](../robot-docs/extensions.md#external-extensions-in-nix-builds).

## Run the web gateway at login

`services.albedo.web.enable` declares a separate `albedo-web.service` systemd
user unit on Linux or `systems.albedo.web` LaunchAgent on macOS. It runs
`albedo-web` in the foreground with its browser opener disabled. The gateway
connects to the local daemon and can start it on demand. Set
`services.albedo.enable` as well to manage that daemon through Home Manager.

```nix
{
  services.albedo.enable = true;
  services.albedo.web = {
    enable = true;
    port = 4317;
  };
}
```

`services.albedo.web.allowedNetworks` defaults to `null`. Like `albedo web`, the
gateway uses saved networks first. With no saved networks and no bind URL, it
serves the tailnet when one is available. Otherwise it serves loopback alone.
Set `allowedNetworks = [];` for loopback only. Set a list such as
`[ "192.168.1.0/24" ]` to choose networks yourself.

Set `services.albedo.web.bindURL` to choose the listen address. The example
below listens on all IPv4 interfaces. It admits clients on the given network and
on loopback.

```nix
services.albedo.web = {
  enable = true;
  bindURL = "http://0.0.0.0:4317";
  allowedNetworks = [ "192.168.1.0/24" ];
};
```

If the URL has no port, the gateway uses `services.albedo.web.port`. Use
`"http://127.0.0.1"` for a loopback listener. With a non-loopback bind URL and
no network list, any device that can reach the listener can connect. An empty
`allowedNetworks` list requires a loopback listener.

`services.albedo.web.noAuth` defaults to `null`. A loopback gateway then opens
without sign-in, while a non-loopback listener, a public URL, and Tailscale
Serve require sign-in. Set `noAuth = false;` to require sign-in on loopback too,
or set `noAuth = true;` to turn sign-in off. With sign-in off, every device that
can reach the gateway and pass its network checks can control the daemon. Home
Manager sets `bindURL` and `noAuth` for this service on its own, so CLI
configuration and environment variables do not change them.

`services.albedo.web.tailnetHttps` defaults to `false`. Set it to publish the
gateway through `tailscale serve` on this machine's MagicDNS name, as
`albedo web --tailnet-https` does. Browsers then reach the page over https,
which notifications and the clipboard require. HTTPS certificates must be
enabled for the tailnet, and the https:443 root must be free or already proxy
this listener.

```nix
services.albedo.web = {
  enable = true;
  bindURL = "http://127.0.0.1:4317";
  tailnetHttps = true;
};
```

With the default network settings, the gateway also answers plain HTTP on its
tailnet address. An explicit `allowedNetworks` selects the networks whose local
addresses the gateway serves. Set `bindURL = "http://127.0.0.1:4317";` to
restrict direct HTTP access to loopback. Sign-in is required by default. Setting
`noAuth = true;` disables it. For tailnet HTTPS, the gateway discovers
`tailscale` on its service PATH and needs permission to configure Tailscale
Serve. Use a fixed gateway port so the service can reclaim its listener after a
restart.

`allowedNetworks = [];` serves loopback only and leaves the gateway nothing to
publish, so the module refuses it together with `tailnetHttps`.

The package defaults to `services.albedo.package`. The gateway uses the same
home and writes to `web.log`. Run `albedo web status --json` to inspect the
gateway, and run `albedo web` to open its link. Read
[Use it from your other devices](web.md#use-it-from-your-other-devices) for
gateway options outside Home Manager.

Set `services.albedo.irohRelay` to choose the relay that paired browsers connect
through. Leave it unset to let the daemon pick the closest of n0's public relays
when an invitation first turns pairing on with no app paired.

Before enabling the declaration, stop any detached gateway with
`albedo web --stop` or remove a CLI-installed web service with
`albedo web uninstall`. If `albedo web --stop` refuses, follow
[Stop a gateway by hand](web.md#stop-a-gateway-by-hand).

An existing listener prevents the declared gateway from starting. If you already
activated with a detached gateway running, disable the web declaration and
activate, stop the old gateway, then enable the declaration and activate again.

## Install skills

`programs.albedo.skills` links named skill directories into `~/.albedo/skills`
when the terminal client, desktop app, or daemon service is enabled. Use the
same directory sources for other agents to share skills:

```nix
{
	programs.albedo.enable = true;
	programs.albedo.skills = {
		review = ./skills/review;
		changelog = pkgs.writeTextDir "SKILL.md" ''
			---
			name: changelog
			description: Write a changelog entry for a completed change.
			---
			Describe the user-visible change in one sentence.
		'';
	};
}
```

Each directory must contain `SKILL.md`. Its frontmatter name must match the
attribute name. Scripts and other resources remain available beside it. Skill
contents enter the Nix store, so keep secrets elsewhere.

Albedo also discovers `~/.agents/skills`. You do not need to declare those
skills again. A skill in `.albedo/skills` wins over one with the same name in
`.agents/skills` at the same scope. Project skills take precedence over both
user directories. Run `/reload session` in an existing session after activation
to pick up changes, or start a new session. No daemon restart is needed.

## Declare global settings

Set `services.albedo.settings` to native JSON objects for your global settings:

```nix
{
	services.albedo = {
		enable = true;
		settings = {
			config.active = "local";
			config.providers.local = {
				extension = "openai";
				baseUrl = "http://127.0.0.1:8000/v1";
				protocol = "chat_completions";
				model = "your-served-model";
			};
			extensions.enabled.mcp = true;
			extensions.subagents.maxOpenChildren = 8;
			capabilities.global.skills."example-skill" = false;
			picker.thinking = true;
		};
	};
}
```

| Key            | File under `${home.homeDirectory}/.albedo` | Native fields                                             |
| -------------- | ------------------------------------------ | --------------------------------------------------------- |
| `config`       | `config.json`                              | `active`, `providers.<name>.baseUrl`, `model`, `protocol` |
| `extensions`   | `extensions.json`                          | `enabled`, `subagents`, `mcp.servers`, extension sections |
| `capabilities` | `capabilities.json`                        | `global.skills`, `global.instructions`, `global.mcp`      |
| `picker`       | `picker.json`                              | `thinking`, `tools`, global UI preferences                |

These native keys differ from the HTTP API. Session preferences stay in SQLite.
The option checks JSON types, not Albedo's schema, so Albedo can still reject a
valid JSON value when it reads the file. All declared values enter the
world-readable Nix store. Keep credentials in Albedo's credential store.

An `openai` profile targeting a custom local or tailnet endpoint that needs no
API key can omit `accountId` and `apiKey`. When no key or matching environment
variable is configured for that endpoint, Albedo sends requests without an
`Authorization` header and needs no entry in `creds.json`. Set
`accountId = null;` if you previously saved a placeholder pin in `config.json`
and want Home Manager's merge to clear it.

Declared nested values win, undeclared keys survive, and arrays replace existing
arrays. Removing a declared key keeps its last stored value. An empty document
or a disabled service stops managing the file and leaves it in place. New files
use mode 0600. Existing files keep their modes, even permissive ones.

### Activate with the daemon stopped

Activation merges into files the daemon also writes, and it does not stop the
daemon itself. A running daemon can overwrite the merge, including by replaying
its settings journal. To apply settings reliably:

1. Stop the daemon with `albedo daemon --stop`, and stop every other Albedo
   process that uses this home.
2. Activate your home-manager configuration.
3. If the daemon is not running afterwards, start it with `albedo daemon`.

When the service is enabled and activation manages at least one nonempty
settings document, its preflight refuses an existing
`${home.homeDirectory}/.albedo/.settings-recovery` before the write boundary. It
also refuses a dangling symlink at that path. Start Albedo so it finishes
recovery, stop it, then activate again.

Activation merges one file at a time in alphabetical order. If a later file
fails, for example because it holds malformed JSON, the earlier files stay
merged and activation stops. Fix the file and activate again.

When declarations change, home-manager normally restarts a running service.
Reapplying unchanged declarations over interactive edits does not request a
restart, so a running daemon can keep cached settings. Restart it with
`albedo daemon --stop` and `albedo daemon`. With
`systemd.user.startServices = "suggest"` or `false`, run the suggested commands
yourself. See [Daemon service](daemon-lifecycle.md#daemon-service) for lifecycle
limits.

## Share MCP servers with other clients

home-manager's `programs.mcp.servers` declares MCP servers once for several
clients. To add them to Albedo's `mcp.servers` in `extensions.json`, set
`services.albedo.enableMcpIntegration`:

```nix
{
	programs.mcp = {
		enable = true;
		servers = {
			everything = {
				command = "npx";
				args = [ "-y" "@modelcontextprotocol/server-everything" ];
			};
			codeberg = {
				command = "forgejo-mcp";
				args = [ "transport" "stdio" "--url" "https://codeberg.org" ];
				env.FORGEJO_ACCESS_TOKEN.file = "/run/secrets/codeberg_token";
			};
			context7 = {
				url = "https://mcp.context7.com/mcp";
				headers.CONTEXT7_API_KEY = "{env:CONTEXT7_API_KEY}";
			};
		};
	};
	services.albedo = {
		enable = true;
		enableMcpIntegration = true;
	};
}
```

The import does nothing unless `services.albedo.enable`,
`services.albedo.enableMcpIntegration`, and `programs.mcp.enable` are all set.
Albedo does not read `~/.config/mcp/mcp.json`, the file `programs.mcp` writes
for other clients.

A server with `url` becomes an `http` server. A server with `command` becomes a
`stdio` server. An `Authorization` header of `"Bearer {env:NAME}"` becomes
`bearerTokenEnvVar`, so a token is named once for every client. Other fields,
including Albedo's own such as `cwd`, `bearerTokenEnvVar`, `enabledTools`, and
`callTimeoutMs`, are copied as written. If at least one server is imported,
`enabled.mcp` is set to `true`, so the `mcp` extension starts enabled. To keep
it disabled, declare `services.albedo.settings.extensions.enabled.mcp = false`.

### Server names and values Albedo accepts

Evaluation fails with a message naming the server when an imported server cannot
work in Albedo:

- A name must start with a letter or digit, use only letters, digits, `_`, and
  `-`, and have at most 64 characters.
- `type` must be `stdio` or `http`. Albedo has no `sse` transport.
- An `env` or `headers` value that contains `{env:` or `{file:` must be a whole
  `"{env:NAME}"` placeholder with a valid variable name, except an
  `Authorization` header of exactly `"Bearer {env:NAME}"`. That header becomes
  the server's `bearerTokenEnvVar`, which Albedo sends as the bearer token. The
  header is dropped and the other headers arrive as written. Albedo fills no
  placeholder inside text anywhere else, so `"Bearer {env:TOKEN} extra"` is
  refused.
- A server cannot name two variables for one token. An `Authorization` bearer
  header and a different `bearerTokenEnvVar` fail evaluation.

Albedo sends a literal `env` or header value as written. A whole `"{env:NAME}"`
value becomes Albedo's `{ "env": "NAME" }` reference, which reads `NAME` from
the daemon's environment when the server connects.

Because the daemon runs under systemd or launchd rather than your shell,
variables from your shell profile are not set there. Give the service the
variable, for example with
`systemd.user.services.albedo.Service.EnvironmentFile` on Linux or
`launchd.agents.albedo-daemon.config.EnvironmentVariables` on macOS, or save the
secret through `/mcp` instead. If the variable is missing, that server does not
connect.

A stdio server gets only `HOME`, `PATH`, `TMPDIR`, `TEMP`, `TMP`, and the
variables its `env` names, not the rest of the daemon's environment.

An `env` entry with `file` runs the server through a script that home-manager
generates. Because the script reads the file each time the server starts, the
secret never enters the Nix store, and `/mcp` shows the script as the server's
command.

That script runs `cat` from the service `PATH`. If your home-manager profile
does not provide coreutils, add `pkgs.coreutils` to `home.packages` and ensure
that `cat` is available before relying on a file-backed variable. A bare
`command` such as `forgejo-mcp` is looked up on the same service `PATH`. See
[Tools available to the daemon](#tools-available-to-the-daemon).

### Override an imported server

For the generated declaration, a server under
`services.albedo.settings.extensions.mcp.servers` replaces the shared server of
the same name. Supply its full definition:

```nix
{
	services.albedo.settings.extensions.mcp.servers.context7 = {
		type = "http";
		url = "https://mcp.context7.com/mcp";
		bearerTokenEnvVar = "CONTEXT7_TOKEN";
	};
}
```

Values in Albedo's settings use Albedo's native form, such as
`env.TOKEN.env = "VARIABLE"`, and are not translated.

### What activation keeps

Imported servers merge into `extensions.json` like other declared settings:

- Secrets saved through `/mcp` stay in `creds.json` and override direct `env`
  and header values. A file-backed environment wrapper sets its variables
  afterwards, so the file values win over saved credentials. To use a saved
  credential instead, remove the file reference from the declaration and
  activate again. Activation never reads or changes `creds.json`.
- A server you switch off in `/mcp` stays off, unless the declaration sets
  `enabled`.
- Removing a server from `programs.mcp.servers`, or turning the integration off,
  leaves the server and `enabled.mcp` in `extensions.json`. Delete the server
  with Ctrl+D in `/mcp`.
- Keys you remove from a server stay in the file. If you switch a server between
  `command` and `url`, the old transport's keys stay. The server still connects,
  but `/mcp` refuses to edit it. Delete it with Ctrl+D in `/mcp`, then activate
  again to write it fresh.

## Tools available to the daemon

On Linux the daemon and web gateway inherit the systemd user manager's `PATH` at
startup. This keeps host-specific directories in order, including the NixOS
`/run/wrappers/bin` entry that supplies `sudo`. The service launchers append
missing directories for the Home Manager profile, the configured Nix package (if
any), the multi-user Nix profile, NixOS wrappers and system tools, and standard
system directories. A command already on the manager's path wins.

Use `systemctl --user show-environment` to check what the manager supplies. The
services do not wait for a graphical login or read shell startup files.
Importing a new environment does not change an already running service. To set
an exact search path instead, set `systemd.user.sessionVariables.PATH` to a
complete list of directories separated by colons. This also affects other user
services. Include the profile and system directories you need; systemd does not
expand `$PATH` in a unit's `Environment=` setting.

On macOS the default search order remains the Home Manager profile, the
configured Nix package when present, `/run/current-system/sw/bin`, then
`/usr/local/bin`, `/usr/bin`, `/bin`, `/usr/sbin`, and `/sbin`. To replace it,
set `launchd.agents.albedo-daemon.config.EnvironmentVariables.PATH` with
`lib.mkForce`. Include any Homebrew directories you need.

Install tools through `home.packages` and keep the Home Manager profile on any
replacement path. The daemon package provides its own runtime.

## macOS permissions and the app bundle

On macOS the LaunchAgent runs the daemon from `Albedo.app`, a static trampoline
bundle that carries the bundle identifier `systems.albedo.daemon` (declared in
`AssociatedBundleIdentifiers`) and executes `ALBEDO_BIN` from the LaunchAgent
environment. The CLI recognizes this absolute executable path when it inspects
the Home Manager service with `albedo daemon status`. Because `Albedo.app` does
not embed any `albedo` Nix store path or version, its binary and code-signature
`cdhash` stay unchanged across Albedo updates, so macOS TCC permissions (Full
Disk Access, App Management, and Automation) survive updates automatically. Set
`services.albedo.appBundle = null;` to run the package executable directly.

When `targets.darwin.copyApps.enable` is enabled (the default for macOS state
versions 25.11 and newer), the module adds the bundle to `home.packages`. Home
Manager installs it in `targets.darwin.copyApps.directory`, which defaults to
`Applications/Home Manager Apps` under your home directory. The LaunchAgent runs
that copy and restarts whenever `services.albedo.package` or settings change.
Set `services.albedo.installAppBundle = false;` to use the store bundle.

To keep TCC grants stable even across `nixpkgs` toolchain rebuilds of
`Albedo.app`, create a self-signed Code Signing certificate in Keychain Access
(or use an Apple Development identity) and set
`services.albedo.darwinSigningIdentity`:

```nix
services.albedo.darwinSigningIdentity = "Albedo Local Signing";
```

Activation signs the installed `Albedo.app` copy after `copyApps` with
`--identifier systems.albedo.daemon`, binding macOS TCC to the signing
certificate instead of an ad-hoc `cdhash`.

To install the bundle as a system application instead, add it to your nix-darwin
configuration:

```nix
environment.systemPackages = [self.packages.${system}.albedo-app];
```

In Home Manager, disable the user copy and point the service at the system
installation:

```nix
services.albedo.installAppBundle = false;
services.albedo.darwinProgramPath = "/Applications/Nix Apps/Albedo.app/Contents/MacOS/albedo";
```

## Migrate an installed service

Before enabling the declaration, run `albedo daemon uninstall` with the client
that owns your existing service, then activate your home-manager configuration.
Because CLI-installed and home-manager services have different names, leaving
both registered makes service control ambiguous and causes Albedo to refuse
service mutations.

If both are already registered, reconcile them in three steps:

1. Disable the home-manager service and activate.
2. Uninstall the CLI service with `albedo daemon uninstall`.
3. Enable and activate the home-manager service again.

Once home-manager owns the declaration, use home-manager to update or remove it.
Albedo refuses `daemon install` and `daemon uninstall` for external
declarations. It can start a supported, already loaded idle service and stop its
authenticated daemon, but it never reloads or bootstraps an external
declaration. It reads the loaded registration rather than the service file,
though the file must still exist.

## Apply service changes

home-manager owns registration and activation. Follow the
`systemd.user.startServices` setting of the home-manager version in your
configuration. The pinned version defaults to `true`, which uses `sd-switch`.
Changed active services normally restart, wanted inactive services can start,
and removed active services stop.

With `suggest`, run the suggested commands yourself. home-manager can skip
reload if the user manager is unavailable. Until the reload, systemd reports
`NeedDaemonReload=yes` for a changed unit and Albedo refuses to start it.

On macOS, home-manager uses the GUI domain and waits for the Nix store before
exec. Its activation handles agent replacement. A disabled launchd override
blocks start until its owner or operator resolves the override. Albedo does not
change it, and home-manager activation does not guarantee that it is cleared.

On macOS, file edits do not change the loaded registration until you activate
again. A failed activation can leave the old loaded definition, and Albedo
starts what the manager holds. Inspect `albedo daemon status` after a change.
Package selection alone does not prove which daemon is running. See
[Daemon service](daemon-lifecycle.md#daemon-service) for shutdown and kernel
survival limits.

## Implementation and verification

Use these repository sources when changing a declaration or investigating
activation:

- [`module.nix`](../nix/home-manager/module.nix) defines Albedo options, MCP
  translation, service environments, settings preflight, and activation
  ordering.
- [`evaluation.nix`](../nix/home-manager/evaluation.nix) evaluates client and
  service combinations, settings, MCP imports, and generated native
  declarations.
- [`check-home.sh`](../nix/home-manager/check-home.sh) exercises generated
  activation fragments, including existing-file modes, merge precedence,
  recovery-record refusal, and partial failure. A later file failure leaves
  earlier file merges in place.
- [`check.nix`](../nix/home-manager/check.nix) runs those checks and compares
  rendered services with the fixtures used by the
  [CLI registration tests](../cli/internal/platform/loginservice/daemon_selection_test.go).
- [`flake.lock`](../flake.lock) pins the home-manager input used for these
  checks. A consumer can select a different home-manager revision, whose
  activation behavior must be checked separately.

The settings preflight exists only when `services.albedo.enable` is true and the
effective settings contain a nonempty document. Declaring no managed settings
does not install a universal recovery guard. Keep the daemon stopped while
merging files, and do not delete its recovery record by hand.
[Runtime settings recovery](../robot-docs/settings.md#persistence-and-recovery)
uses the daemon's lock and journal, not the activation merge procedure.

Generated-service checks do not exercise every real native-manager behavior. The
[daemon lifecycle verification guide](daemon-lifecycle.md#implementation-and-verification)
links the optional native procedures and explains their scope.
