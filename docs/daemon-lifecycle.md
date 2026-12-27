# Daemon attachment and local startup

The CLI launches its sibling `albedo-server` when it needs to start the daemon.
Running `albedo-server` directly runs the daemon in the foreground, and
`albedo-server` replaces itself with the selected Gleam runtime launcher.
`ALBEDO_DAEMON` selects that underlying launcher. Existing connections and
daemon stop operations can run without the server executable.

Albedo's API connection and its local process launcher have separate jobs. A
client can attach to a supplied endpoint without reading local installation
files, starting a process, or replacing one.

The [localdaemon package](../cli/internal/localdaemon/lifecycle.go) owns
discovery and launch. The [API adapter](../cli/internal/daemon/connection.go)
owns attachment and compatibility checks.
[HTTP API behavior](http-api-design.md) defines the public operations.

## Prometheus metrics

Metrics are off by default. In the terminal, open `/settings` and choose
**Prometheus metrics**. In the WebUI, open **settings → appearance**. Both
controls save the same daemon-wide preference. The switch shows the requested
state. The text beside it tells you what happened at the last daemon start.

**Restart the daemon to apply a change**, including turning metrics off. A
running listener continues serving until then. Restarting clears the counters.
Before turning metrics on, supply both variables to the daemon process at each
start, not to the browser or a client attached to an existing daemon.

- Set `ALBEDO_METRICS_PORT` to a free, fixed TCP port from 1 through 65535.
- Set `ALBEDO_METRICS_TOKEN` to a separate random secret of 32 to 256 ASCII
  letters, digits, hyphens or underscores. For example, generate 32 random bytes
  with `python3 -c 'import secrets; print(secrets.token_hex(32))'`. Store the
  same secret in a private file readable by Prometheus. Never give Prometheus
  the daemon token or `daemon.json`.

With no saved preference, a valid pair enables metrics even on first launch. Use
`albedo daemon status` to identify who starts the daemon. For a standalone
daemon, let active work finish, run `albedo daemon --stop`, then run
`albedo daemon` with both variables exported.

For a managed service, check with the service owner before enabling metrics.
Exporting variables in the client shell or rerunning the installer does not
restart the service. On [Linux](#linux-services-installed-by-the-cli), the CLI
installer does not copy either variable into the unit. Do not add them with
`Environment=`, `EnvironmentFile=` or a custom drop-in. The CLI's
[ownership checks](../cli/internal/platform/loginservice/daemon.go) reject these
changes and can block lifecycle commands even if attachment works.

An explicit off takes precedence over both variables. Saving on without the
variables does not start a listener. If startup reports missing or invalid
configuration, check both variables and that `picker.json` is readable. For a
bind failure, free the configured port or choose another. Restart, then check
`up` in Prometheus. Settings never return the port or bearer. See the
[operator guide](metrics.md) for queries.

For a local Prometheus server and port 9384, add this job to `scrape_configs`:

```yaml
- job_name: albedo
  scrape_interval: 15s
  scrape_timeout: 2s
  authorization:
    credentials_file: /etc/prometheus/albedo.token
  static_configs:
    - targets: ["127.0.0.1:9384"]
```

The [listener](../apps/albedo/src/albedo/http/http_metrics.gleam) accepts
`GET /metrics` on IPv4 loopback with the metrics bearer. Use `127.0.0.1` or
`localhost` and the configured port in the Host header. Requests with an Origin
header are refused. The WebUI and the daemon API do not serve metrics. If
configuration or binding fails, the daemon logs the error and continues without
metrics. It never searches for an alternate metrics port.

Monitor Prometheus `up` for failed scrapes. A successful scrape establishes that
the registry answered. It says nothing about kernel or provider health. See
[Prometheus metrics](../robot-docs/metrics.md) for coverage of turns, model
calls, tools, cells, storage, schedules and daemon pressure, including limits
and reset behavior. To compare the time spent waiting for tools with time spent
on model calls, graph the following rates separately. They measure seconds of
work per second across sessions, not fractions of a turn.

```promql
rate(albedo_tool_wait_duration_seconds_sum[5m])
```

```promql
sum by (job, instance) (rate(albedo_session_model_attempt_duration_seconds_sum[5m]))
```

For tool failures, group `rate(albedo_tool_outcomes_total[5m])` by `outcome`. A
blocked call and a tool returning an error are different outcomes. A tool call
can run many Python operations, including ones whose errors the code catches.

## Connection flow

1. `Discover` reads the local record and probes its authenticated `/server`
   resource. It reports absence, a proven stale record, or a running daemon. A
   record is proven stale when its endpoint refuses the connection, or when its
   recorded process has exited and nothing holds the home's storage lock.
   Another process can bind a crashed daemon's port, so whatever responds on
   that port says nothing about the home.

   Invalid records, authentication failures, unreachable endpoints, and
   unhealthy daemons return actionable errors. A failed health check does not
   authorize another launch.

2. `Attach` validates the protocol and required capabilities, then returns an
   API connection. Build identity is update information. A different build with
   the required API remains usable.
3. The ordinary interactive CLI offers to restart a running daemon when the
   candidate build may differ from the running one. Content digests decide when
   both sides hashed their code trees, build labels decide otherwise, and an
   unprovable comparison keeps the offer. Proven sameness attaches without
   asking. Keeping the daemon is the default, and the prompt warns that
   restarting interrupts active work across sessions. Scripts keep a compatible
   daemon and report incompatibility instead of replacing it.
4. `Launch` starts a local daemon only under the application's policy.
   Concurrent launchers coordinate through a persistent advisory
   `launcher.lock`. The daemon's storage lock remains the authority for home
   ownership.
5. `Upgrade` requires the exact snapshot approved by the caller. It validates
   the replacement executable before stopping anything, rechecks the approved
   target, drains the supported daemon, and launches its replacement. If the
   target changed, the caller must obtain fresh approval. Unknown protocols
   cannot authorize shutdown.

### Shutdown and protocol compatibility

`albedo daemon --stop` inspects the existing daemon without prompting or
starting one. An absent or stale daemon needs no shutdown, and discovery
failures are reported. Its Python kernels keep running for the next daemon to
attach to. `--kernels` ends them as well, after each session saves its
variables.

SIGTERM to the PID in `daemon.json` runs the same shutdown as
`albedo daemon --stop`. It interrupts turns and cells, stops shell commands, and
keeps Python kernels for reconnection. Repeated SIGTERMs do not restart
shutdown. The daemon bounds the drain and has a fallback VM stop, though those
deadlines do not guarantee that every external effect has stopped. Early in
startup, SIGTERM can bypass the drain or be lost. Service managers that also
kill the kernel processes prevent reconnection.

A protocol 2 daemon has no `/server` resource. When that route returns 404 and
`daemon.json` reports a different protocol, discovery reports incompatibility.
It preserves the record and does not authorize attachment, shutdown, or launch.
Stop that daemon with its matching client, then launch the protocol 5 client.
The current client does not call older API routes.

## Machine mesh

The mesh is off by default. After publishing `daemon.json`, the active daemon
checks `$ALBEDO_HOME/mesh/enabled` once a second. A standby does not run this
check. The flag must be a regular file with mode `0600`. Without it, the daemon
starts no mesh helper and contacts no mesh relay.

With the flag present, the daemon runs `runtime/services/mesh/serve.py` under
the kernel interpreter with the kernel's filtered environment. The helper starts
`albedo-iroh mesh` with a machine identity separate from the browser pairing
identity. It reads the local loopback port and bearer from `daemon.json`. The
daemon passes no credentials on the command line.

Removing the flag or stopping the daemon closes the helper's stdin. The helper
then stops its child. Replacing the flag to change a name does not restart the
helper. If startup fails or the helper exits while enabled, the daemon retries
with a delay that doubles from one second to one minute. After a minute of
uptime, the next failure starts again at one second. Browser pairing and the
mesh have separate supervisors.

## Pairing process

Pairing needs a second process next to the daemon, `albedo-iroh`. It registers
with a relay, accepts connections from paired browsers, and forwards each
request to the daemon on loopback. Read
[Pair a browser on another device](web.md#pair-a-browser-on-another-device) for
the user steps.

The daemon starts `albedo-iroh serve` on the first browser invitation and at
daemon startup while browser pairing stays on. A daemon with both browser
pairing and the mesh off starts no `albedo-iroh` process and contacts no relay.

After the relay is ready, the companion also tries to listen on `127.0.0.1:4319`
for encrypted iroh traffic from `https://app.albedo.sh`. This port serves no
HTTP API. A busy port disables the shortcut, not pairing.

Packaged launchers and the checkout launcher select the bundled `albedo-iroh`.
Set `ALBEDO_IROH_BIN` to use another path. A daemon with no bundled path and no
override searches its `PATH`.

### Relay selection and changes

The relay comes from the value you saved with
`albedo pair config --relay <origin>` or with the **relay** field in **pairing**
under **settings**. With no saved relay, the daemon reads `ALBEDO_IROH_RELAY`
from its environment when the process starts. Home Manager sets that variable
from `services.albedo.irohRelay`. With neither value, the daemon uses the relay
it chose automatically, and before it has chosen one, it uses the built-in US
East relay.

The daemon chooses automatically when the first invitation turns pairing on
without a saved relay, `ALBEDO_IROH_RELAY`, or any paired app. It runs
`albedo-iroh nearest`, which connects to n0's four public relays from this
computer at once and names the first one it connects to, within about seven
seconds. A relay this computer cannot connect to is never chosen. The daemon
saves that relay in `iroh-grants.json` before it starts `albedo-iroh`, or saves
the built-in relay if the measurement fails.

Turning pairing off during the measurement cancels that invitation, and pairing
stays off. An invitation request may take up to 33 seconds in all, and
`albedo pair` waits 35. The daemon log names the relay it chose, or reports that
the measurement failed. Because n0 runs these relays and rate-limits them, save
your own relay if you need higher limits.

The saved choice does not change by itself. Remote apps need the saved relay to
find the daemon after a network change or a restart. Only clearing the relay
measures again. A home whose `iroh-grants.json` predates the automatic choice
keeps the US East relay, which its paired apps use, without measuring.

The daemon does not check `ALBEDO_IROH_RELAY` when it starts. If `albedo-iroh`
cannot use that relay, it exits, the daemon log names the relay, and the daemon
retries with a growing delay until you fix the value or save another relay. Each
new invitation names the selected relay, and the browser connects to the relay
its invitation names.

`albedo-iroh` keeps its endpoint key in `iroh/` under the daemon home. The
daemon gives the process a bearer token for its loopback calls that lasts for
the life of the process. That token opens the pairing callbacks and the routes
the process forwards for paired browsers. The daemon refuses a call with any
other token at once, even while it is busy saving a pairing change.

A paired browser and `albedo-iroh` must come from builds that speak the same
protocol version. After you upgrade Albedo, an open paired tab from the old
build fails to connect, reloads once, and connects with the new build. If the
website serves a newer build than the one running on your computer, the page
keeps retrying until you upgrade Albedo there.

The [iroh lifecycle actor](../apps/albedo/src/albedo/http/iroh/iroh.gleam) runs
`albedo-iroh`, restarts it after a failure, and gives each start a fresh bearer
token. The wait between starts grows and caps at 60 seconds. The daemon's local
listener stays up while the actor retries.

Losing the process clears any waiting invitation. Each wait for an invitation
has a time limit, a newer request replaces a pending wait, and turning pairing
off cancels the wait. The daemon closes the process's input pipe when you turn
pairing off and when the daemon exits, and `albedo-iroh` reads that closure as
its shutdown signal.

A paired app can turn pairing off too. Because its own connection runs through
`albedo-iroh`, the daemon does not close that process at once. `albedo-iroh`
stops taking new requests and closes every other connection and open terminal,
then finishes sending the app its reply. The daemon closes the process when the
process reports the reply delivered, when the process exits, or after five
seconds. A change from the CLI or the page from `albedo web` closes the process
at once.

A paired app can move the relay without losing its way back:

1. `albedo-iroh` connects to the new relay while keeping the old relay working.
2. The app connects through the new relay and confirms the move there.
3. Only after confirmation does the daemon save the new relay and drop the old
   one, after which other paired apps need a new invitation.

If `albedo-iroh` cannot reach the new relay within 18 seconds, or if the app
does not confirm within a minute after that, the daemon drops the new relay and
keeps the old one. Removing that app, turning pairing off, or making any other
address change also ends the move. Nothing is saved before confirmation, so a
daemon restart during a move keeps the old relay. A relay change from the CLI or
the page from `albedo web` takes effect at once, and every paired app needs a
new invitation.

### Grant persistence and verification

The daemon saves the pairing enabled state and the list of paired apps in
`iroh-grants.json`. The file is private. It stores the enabled state, the
grants, the public keys you revoked, the saved addresses, and `automatic_relay`,
which is null before the daemon chooses a relay.

The daemon writes version 2 and reads versions 1 and 2. A version 1 file without
`automatic_relay` reads as the US East relay. A daemon built before the
automatic choice reads only version 1 and refuses a version 2 file, keeping
pairing off rather than starting `albedo-iroh` on a different relay than your
apps paired through.

The daemon flushes `iroh-grants.json` and its folder to disk before reporting a
change as done, so a revoke or disable it reported survives a power loss. If the
folder cannot be flushed, the change still takes effect at once, but the daemon
reports an error and reports later pairing changes as failed until a flush
succeeds. After a restart, the daemon flushes the folder once more before
reporting any pairing change, because the file it read may be the one whose
flush failed. Turning pairing off from the CLI always stops `albedo-iroh`, and
still reports the error while flushing fails.

For each request, the daemon checks the browser's public Ed25519 key against
that list. [The pairing API](api-internal-companion.gen.md) defines those calls.

`albedo-iroh` also asks the daemon about once a second whether each connected
key is still paired. It closes a connection when the daemon reports that the
grant is gone, tolerates three consecutive checks that the daemon could not
respond to, and closes the connection on the fourth. Revoking a key does not
stop work already running. A revoked key stays revoked, and the browser makes a
new key when you pair it again.

The actor records the last connection date when a pairing succeeds or a browser
reconnects. The one-second checks and normal requests leave that date alone. A
list you read while the daemon runs shows the new date at once. The daemon
writes connection dates to disk in batches on a one-minute timer, and a grant
change writes the latest dates too. A daemon exit before the next batch can lose
recent connection dates.

Restoring an older copy of `iroh-grants.json` can bring back a revoked grant and
can also turn pairing back on. If you restore a daemon home with its old
endpoint key, review the grants and the enabled or disabled state before letting
the process become reachable again.

## Daemon log

[`localdaemon`](../cli/internal/localdaemon/log.go) rotates `daemon.log` at
startup when it exceeds 32 MiB. It keeps the last 8 MiB of complete lines in
`daemon.log.1` and starts `daemon.log` with the last 1 MiB, followed by a
rotation boundary line. Each rotation replaces the previous archive. A running
daemon's log is not rotated, so readers' offsets stay valid throughout its life.

The [server entry point](../cli/cmd/albedo-server/main.go) reopens inherited log
descriptors before starting the runtime. That reopen covers launchd and
systemd's append-mode output without changing their service definitions.
Rotation replaces files rather than truncating them. An older process can still
write through its old descriptor, but those writes are no longer in the named
log files. Output to a terminal or a different destination is unchanged.
`albedo daemon status` keeps its existing output and does not rotate the log.

Inspection tools search backwards in 64 KiB blocks for the current daemon's
`inspect: node` announcement. They do not load the whole log, even if that
announcement is older than the retained tail of a typical short run.

## Daemon service

### External declarations

Home-manager and other declaration owners can supply a supported native service.
For the default home, declarative services use `albedo.service` on Linux or
`systems.albedo.daemon` on macOS, while CLI-installed services retain their
per-home names. If both are registered, clients may attach but refuse service
mutations until the registrations are reconciled. Custom homes retain their
per-home names.

For the two stable names, Albedo reads the loaded registration rather than the
service file. It starts a loaded idle registration with supported command
arguments, the matching daemon home, and supported lifecycle settings. For a
shell wrapper, Albedo recognizes the argument layout without interpreting the
shell command, and the declaration owner is responsible for that command. Albedo
stops that registration's authenticated daemon over HTTP. A file must still
exist under the stable name, and Albedo checks only that it exists.

Albedo never installs, rewrites, reloads, enables, disables, bootstraps, or
uninstalls an external declaration. Reconcile or remove it through its owner.
See [Manage albedo with home-manager](home-manager.md) for configuration and
migration.

On macOS, file edits do not change the loaded registration until its owner
activates them. On Linux, a changed referenced unit reports
`NeedDaemonReload=yes`, and Albedo refuses to start it until the owner reloads.
Albedo does not detect a declaration replaced after its last observation, and
the manager starts whatever it holds. Unsupported service control still permits
compatible authenticated attachment.

### Linux services installed by the CLI

On Linux, the first `albedo daemon install` creates, starts, and enables a
systemd user service. Running it again refreshes the definition without
restarting the daemon or starting a stopped service. Installation requires a
packaged daemon selected by `ALBEDO_DAEMON`. Checkout and AppImage launchers are
unsupported. Stop a running standalone daemon before first installation.

Clients start an installed service through systemd. `albedo daemon --stop` uses
the existing HTTP shutdown and leaves the service stopped until a client or the
user manager starts it. Add `--kernels` to try saving variables before ending
the kernels. `albedo daemon uninstall` removes the service and keeps kernels for
reconnection. Use `albedo daemon status` to inspect the service, or
`albedo daemon status --json` for structured output.

The unit uses `KillMode=process` so daemon stops leave kernels alive, and
`Restart=on-failure` so crashes restart. `RestartPreventExitStatus=75 78`
prevents restarts on two refusals:

- Exit `75` means storage is held elsewhere.
- Exit `78` means a newer Albedo upgraded the home past what this build reads
  (see [downgrades](../robot-docs/migrations.md#downgrades)).

The CLI reports either refusal with what the daemon logged and does not retry
it. A unit installed before exit 78 existed exempts only 75, stays owned, and is
rewritten by `albedo daemon install`.

Kernels end when the user manager exits or the host reboots. A managed build
mismatch prints a notice instead of offering a restart, because the CLI cannot
establish which build the service would start.

The CLI can attach to a compatible daemon beside an edited or unsupported unit,
but refuses lifecycle changes. Fedora's unmodified global timeout-abort drop-in
is supported, while other drop-ins are refused. On a systemd host, an
unreachable user manager also prevents launch and shutdown. A host with no
service file and no registration keeps standalone launch. The
[verification sources](#implementation-and-verification) distinguish policy
tests from native-manager checks.

A failed or cancelled install can leave a running service or enablement links,
so inspect the status before changing anything by hand. Before trying start or
enable, the installer may restore its unchanged file if the original process is
unchanged and no job appeared. After either attempt, it leaves configuration in
place and reports what it could observe.

Running `albedo daemon install` again reloads a unit file the user manager has
not loaded, such as one left by an install whose own reload failed. It also
enables a disabled service without restarting it, finishing an install that
started the service but failed before enabling it. To stop the service from
starting with the user manager, run `albedo daemon uninstall`.

An uninstall that removed the file but whose reload failed leaves the old
definition loaded with no process. Running `albedo daemon uninstall` again
finishes the removal with a reload, and `albedo daemon install` treats the home
as a first installation.

### macOS agents installed by the CLI

#### Agent definition and restart behavior

On macOS, `albedo daemon install` creates one LaunchAgent per Albedo home. It
requires an exec-only packaged or sealed launcher and a captured `PATH`. Albedo
checks the loaded launchd configuration and refuses service changes when it
cannot safely interpret the output. Compatible attachment still works, and a
home with no service file or registration runs standalone.

The agent starts at load and restarts after a failed exit, with rapid failures
throttled and no start limit. Because launchd's `KeepAlive` cannot exempt an
exit status, launchd keeps relaunching a daemon that refused its home with exit
75 or 78. The CLI reports the refusal with what the daemon logged instead of
waiting on the retries. After exit 78, update Albedo or remove the agent with
`albedo daemon uninstall` to stop the retries. Clients bootstrap an owned agent
that is not loaded, or kickstart a loaded idle one.

They replace a loaded registration in one case only. macOS can leave a spawn
between launchd's spawn and the exec of the daemon, which the job reports as
`xpcproxy`, and launchd keeps that job until its registration is removed. This
was seen after the agent's program was replaced: the next spawn was killed with
`OS_REASON_CODESIGNING` and the one after it never reached exec. A client that
sees one spawn of a CLI-owned agent stay there for ten seconds boots the agent
out and bootstraps it again from its unchanged file. No daemon runs under such a
spawn, so this ends no work. An external declaration is left alone, and the
client reports the stuck spawn instead.

The
[loaded-registration parser](../cli/internal/platform/loginservice/daemon_launchd.go)
accepts any inherited environment, because those variables belong to the user's
login session and not to the service. Refusing them would only stop the CLI from
starting an agent that launchd starts with the same variables at login.
`albedo daemon status` names inherited `ALBEDO_`, `DYLD_` and `ERL_` variables
that the service does not set itself, since they can change how the daemon runs,
and prints the `launchctl unsetenv` command that clears them. It never prints
their values. The service's own environment is still checked key by key.

The same parser accepts the shell signing requirement or a complete `cdhash`
requirement with at least one indexed list entry. An indexed entry may have a
blank hash, as in the native capture. A missing or empty list makes the
registration unsupported, even if shell signing fields are present.

#### Stopping and GUI session limits

`albedo daemon --stop` sends the authenticated shutdown to that one daemon
instance and never asks launchd to end the service. The agent stays loaded and
idle, and kernels survive for the next start. `--kernels` ends the kernels too,
provided a daemon is running to ask.

A daemon that keeps failing at startup stays in a retry loop. Status reports it
as retrying, and stop cannot end it because no daemon is ready to ask. For a
CLI-owned agent, `albedo daemon uninstall` removes the registration. For a
home-manager agent, disable `services.albedo.enable` and activate the
configuration.

The agent lives in the GUI user domain. Without a GUI session, a home that has a
service file refuses service changes, while a home without one still runs
standalone.

#### Reinstalling, drift, and overrides

Running `albedo daemon install` again on a loaded agent rewrites only its file,
with no reload step. The loaded registration keeps its old definition, a running
daemon keeps running, and an idle agent stays stopped. For a CLI-owned agent,
attach still works when the file and the loaded definition differ, but start
refuses. Run `albedo daemon uninstall`, then `albedo daemon install`, to
reconcile a supported difference.

Other drift, edits, and overrides behave as follows:

- If the plist of a CLI-owned agent is removed while launchd still holds it,
  status reports it as unsupported and advises `albedo daemon uninstall`.
  Install and start refuse it, while `uninstall` stops the agent's daemon over
  HTTP and boots the agent out.
- An edited file, a different loaded path, or a loaded definition outside the
  supported shape refuses every service change to a CLI-owned agent. Inspect
  those by hand instead.
- For an external declaration, a failed activation can leave the old
  registration loaded, and Albedo starts what launchd holds.
- A disabled override blocks install and start, and Albedo never changes it.
  Status prints the `launchctl enable` command to run by hand. `uninstall` still
  works while disabled and leaves the override in place.

`albedo daemon uninstall` asks a managed daemon to stop first, so kernels
normally survive. If that shutdown fails, if launchd cannot be observed well
enough to tell whether it runs a ready daemon, or if discovery cannot reach the
daemon a running agent holds, `uninstall` ends there and forces nothing down.
Otherwise, `uninstall` removes the registration with one label-level `bootout`
at this home's label. A replacement that arrives after the last check can be
ended by that `bootout`, work in progress included. The checks keep every
replacement they can see, but the last check and the removal are not atomic.

A failed or cancelled change leaves the service file in place, and Albedo does
not roll it back by deleting state. The loaded-registration checks are not a
guarantee against changes the manager does not report. Native-manager checks are
platform-specific, as described under
[Implementation and verification](#implementation-and-verification).

## Authentication and defaults

The daemon owns its home directory and token. By default, it uses `~/.albedo`
and generates a random token. It publishes `daemon.json` atomically with mode
`0600` inside the private home directory. The record contains the endpoint, PID,
protocol, token, and an optional build identity consisting of an `ALBEDO_BUILD`
label and a content [build identity](#build-identity). `daemon.json` is a local
discovery file, not an API compatibility contract. Discovery checks the recorded
PID against the authenticated `/server` response when the daemon reports one.

The shared
[`apps/albedo/priv/bin/albedo-daemon`](../apps/albedo/priv/bin/albedo-daemon)
bootstrap installs VM defaults before Erlang starts. Source, test snapshots, and
packaged startup use that bootstrap. Deliberate `ALBEDO_HOME`, `ALBEDO_TOKEN`,
`ALBEDO_BUILD`, and `ERL_FLAGS` overrides remain available, and operator VM
flags follow the defaults and take precedence. Those flags and the variables
`erl` exports (`BINDIR`, `ROOTDIR`, `EMU`, `PROGNAME`) are for the daemon's VM
alone. The bootstrap saves the launcher's values as `ALBEDO_CALLER_<name>`, and
[`kernel/environment`](../apps/albedo/src/albedo/platform/host/environment.gleam)
gives kernels and model tools those values back, so an Erlang program or a
Makefile a job runs sees the user's environment, not two schedulers.

The local launcher filters provider overrides so saved daemon configuration
remains the source of provider settings. From a source checkout, the bootstrap
first builds through
[`apps/albedo/priv/bin/albedo-build`](../apps/albedo/priv/bin/albedo-build),
which rebuilds albedo's application when it still holds a module that has since
moved into a
[workspace package](../robot-docs/workspace-packages.md#how-albedo-consumes-a-package).

The bootstrap also starts the daemon at a lower CPU priority, raising its
niceness by `ALBEDO_DAEMON_NICE` (default 5, or 0 to turn it off), so a busy
turn yields to games and other foreground work. It exports
`ALBEDO_DAEMON_NICE=0` to the daemon, so kernels, jobs, and any daemon they
launch inherit the lowered priority without lowering it again. `run()` jobs add
their own niceness on top.

Cancellation ends discovery, lock acquisition, startup waits, shutdown waits,
and the restart prompt. It does not kill a detached daemon that has already
started. A client disconnect cannot stop a daemon shared by other clients.

## Build identity

[`build_identity`](../apps/albedo/src/albedo/lifecycle/build_identity.gleam)
owns the digest recipe, shared with the
[CLI candidate reader](../cli/internal/entrypoint/build_identity.go). Both hash
compiled runtime output, not source files, so a package edit becomes visible
after rebuild.

The output is the directory containing the `albedo` application and its sibling
applications. Discovery selects every immediate child with an `ebin` directory,
matching the shipment and snapshot launchers' `*/ebin` code paths. That
selection includes workspace packages, extensions, and third-party dependencies,
and development output also includes compiled test applications. OTP's installed
runtime outside this output and arbitrary extra code paths supplied through
`ERL_FLAGS` are outside this identity. The `ALBEDO_BUILD` label remains
available for launcher identity.

### Digests and build seals

Each application's `ebin` and optional `priv` trees contribute every regular
file, including application metadata, Python files, native helpers, and other
assets. Both walkers skip the source checkout's generated
`albedo/priv/python/.venv` directory. The Python project and its lockfile
contribute to the digest.

Symlinks are followed, including directory links and external helper targets,
while hashing their logical relative paths. Paths use `/`, start with the output
application name, and sort by UTF-8 bytes. SHA-256 consumes each path's bytes
followed immediately by that file's bytes, without separators, timestamps,
permissions, or absolute paths. The shared
[fixtures](../apps/albedo/test/fixtures/build-digest) pin this recipe in Go and
Gleam across package changes, additions, deletions, and linked helper assets.

Missing optional roots contribute nothing, and entries without an `ebin`
directory are not applications. An absent albedo `ebin`, empty application
discovery, unreadable path or file, or broken link within a tree returns an
unknown identity, never a digest of a readable subset. Special files are
ignored. Traversal fails beyond 256 directory levels, bounding directory-link
cycles. Builders must provide readable, stable trees without cycles while
hashing.

Builders write `.build-digest-v2` beside albedo's `ebin` after all application
contents and helper fixups are final. The seal contains exactly 64 lowercase
hexadecimal digits and a newline. Readers ignore old `.build-digest` files and
malformed seals, then hash the output. A valid seal is trusted builder output,
not authentication or a check for later tampering.

Never retain a seal or extension-cache sidecars when changing a sealed tree.
Source `albedo-build` removes them before compiling. `seal_build` removes old
sidecars, calculates the application digest once, writes the extension cache
with that key, and publishes the seal last. Sidecars sit outside `ebin` and
`priv` and do not hash themselves. Nix seals after fixup, release packaging
seals after helper installation and Python bytecode compilation, and test
snapshots seal after copying all applications.

### Daemon runtime identity

The daemon captures its identity once before moving code paths into
`code-cache`, including an unknown identity if hashing fails, and keeps that
boot identity for its lifetime. It removes `code-cache` as the last step before
it halts, so shutdown can still load any module it booted with after a package
upgrade deleted the install, and it halts regardless of how earlier steps end.

Standbys accept only the versioned seal and retain their captured identity
through handover. The CLI uses the same seal validation and recipe. Older
running daemons still report their old root-only digest, so an updated CLI sees
a difference and uses the existing restart confirmation. That check does not
change service ownership, ACP attachment, nonterminal attachment, or restart
recovery. Restart interrupts active work and preserves saved sessions through
the existing recovery flow.

## Client development

Use `Attach(ctx, snapshot, rediscovery)` for a validated API connection. Supply
no rediscovery callback when the endpoint is fixed. A local client can supply
`Rediscover`, which looks for a verified replacement without launching one. API
recovery uses the supplied callback and validates the new endpoint before
installing it. It does not know the client's home directory or executable.

Attachment requires protocol 5 and the `durable_inputs`, `session_replay`,
`collection_invalidation`, and `tool_progress` capabilities. `session_replay`
requires version 2. The other required capabilities use version 1. Optional
features check their own capabilities. Authentication, malformed server
responses, and capability lookup failures propagate to callers.

## Implementation and verification

These sources define the behavior described above:

| Boundary                                                                                                                      | Implementation and evidence                                                                                                                                                                                                                                                                 |
| ----------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Discovery, launcher lock, approved replacement                                                                                | [`localdaemon/lifecycle.go`](../cli/internal/localdaemon/lifecycle.go), [`lifecycle_test.go`](../cli/internal/localdaemon/lifecycle_test.go), and [`startup_test.go`](../cli/internal/localdaemon/startup_test.go).                                                                         |
| Compatibility and attachment                                                                                                  | [`daemon/server.go`](../cli/internal/daemon/connection.go) and [`server_test.go`](../cli/internal/daemon/server_test.go).                                                                                                                                                                   |
| Native service classification and safe control                                                                                | [`localdaemon/service.go`](../cli/internal/localdaemon/service.go) and [`service_test.go`](../cli/internal/localdaemon/service_test.go).                                                                                                                                                    |
| Declarative versus CLI-owned registrations                                                                                    | [`loginservice/daemon_selection.go`](../cli/internal/platform/loginservice/daemon_selection.go) and [`daemon_selection_test.go`](../cli/internal/platform/loginservice/daemon_selection_test.go).                                                                                           |
| launchd parsing and mutation policy                                                                                           | [`daemon_launchd.go`](../cli/internal/platform/loginservice/daemon_launchd.go), its [parser tests](../cli/internal/platform/loginservice/daemon_launchd_test.go), and [launchd policy tests](../cli/internal/localdaemon/service_test.go).                                                  |
| systemd reconciler decisions under faults, drift, races, and foreign or declared registrations                                | [`daemon_service_model_test.go`](../cli/internal/entrypoint/daemon_service_model_test.go) against its [fake manager and daemons](../cli/internal/entrypoint/fake_manager_test.go), and the [regressions](../cli/internal/entrypoint/daemon_service_test.go) it found.                       |
| launchd reconciler decisions under the same conditions, plus relaunches, spawns, disabled overrides, and a missing GUI domain | [`daemon_service_launchd_model_test.go`](../cli/internal/entrypoint/daemon_service_launchd_model_test.go) against its [fake launchd](../cli/internal/entrypoint/fake_launchd_test.go), on Linux, and the [regressions](../cli/internal/entrypoint/daemon_service_launchd_test.go) it found. |
| Real CLI lifecycle workflows against a controlled service manager                                                             | One systemd journey in [`daemon_service_test.go`](../cli/test/e2e/daemon_service_test.go).                                                                                                                                                                                                  |

Controlled-manager tests establish Albedo's policy under their supplied
observations. The fake manager keeps the state systemd keeps for a user unit
(file, loaded definition, enablement, main process, failed result) and fails one
chosen call before or after its effect. The fake launchd keeps the bootstrapped
plist and its path, disabled overrides, runs, last exit, and scheduled
relaunches, and renders `launchctl print` from the captured macOS output.
`loginservice.UseLaunchctl` runs the macOS code paths on Linux, so these checks
run in the gate. They do not prove that every systemd or macOS release produces
those observations.

The optional native procedures are
[`service_linux.py`](../test/manual/services/service_linux.py) and
[`service_darwin.py`](../test/manual/services/service_darwin.py). Their module
instructions describe prerequisites and private test homes. They exercise
installation, shutdown, kernel survival, and service removal against the host's
real manager. A result applies to the tested host and manager version. No
universal version-compatibility guarantee follows from it.

For declarative activation, see
[home-manager verification](home-manager.md#implementation-and-verification).
For client changes, follow [Change the HTTP API](contributing-api.md) and
[Client API ownership](client-api.md).
