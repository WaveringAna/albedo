# Remote kernel (`albedo_ext_remote`)

`"remote"` ([`extension.gleam`](src/albedo_ext_remote/extension.gleam), on by
default) lets Python sessions run tools and supervised jobs on remote hosts over
persistent connections.

- **Requires**: `run`, which owns shared job notifications and their state
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ToolPlugin` (`remote` Python module), `SettingsPlugin` (`remote`
  fields `host`, `remoteCwd`, and `python`)

[`remote.py`](../../python/bindings/execution/albedo_plugins/remote.py) exposes
`remote.connect`, `remote.configure`, `remote.connections`, and
`remote.close_all`. An explicit host takes precedence over `remote.configure()`,
`$ALBEDO_SSH`, and `"remote"` in `extensions.json`. The daemon supplies the
configured defaults through `remote.settings`, including fallback values from
the legacy `ssh` section.

Within one session, `remote.connect()` returns the same live connection for the
same resolved target, requested working directory, Python interpreter and
ordered module list. The key uses the requested directory before login fills in
a missing path. Reuse resets the
[idle timer](../../robot-docs/kernel.md#idle-remote-visits). Concurrent callers
share one startup and the first caller's handshake timeout. Cancelling the last
waiter stops startup. A failed startup or a degraded SSH connection does not
prevent the next call from trying again.

Closing the connection, including on exit from `async with`, closes it for all
callers. `remote.close_all()` also cancels pending starts. After closure, idle
expiry or channel loss, a new connection does not revive old job references.

[`remote_ref.py`](../../python/bindings/execution/albedo_plugins/remote_ref.py)
owns call references and their mirrored results. When the remote kernel runs out
of slots, it evicts older references to finished jobs and other values before
running jobs.
[`remote_commands.py`](../../python/bindings/execution/albedo_plugins/remote_commands.py)
tracks SSH command-mode jobs through launch, completion, and retention.

- Every remote call crosses the network and must be awaited (even calls that are
  synchronous locally). If a call fails before it can be sent, methods on the
  returned reference report the original error. A local `Path` cannot cross the
  connection as job input.
- Remote hosts need Python 3.15+ (or degrade to SSH command mode with `rem.run`
  and `rem.shell`), and jobs spill output on the remote host except in degraded
  command mode. If the local SSH client fails to launch, awaiting the job raises
  the launch error. The job leaves the live list and its captured output records
  the failure. After launch, losing the client can leave the remote command
  running.
- Dropped SSH connections require a fresh `remote.connect`. Failures raise
  `RemoteError`.

## Paired kernels

[`remote_iroh.py`](../../python/albedo_plugins/remote_iroh.py) resolves `box`
and `iroh://box/absolute/path` against a private peer directory under
`$ALBEDO_HOME/iroh/peers/box`. An unknown bare name uses SSH. An explicit
`iroh://` name requires a peer. `ssh://` selects SSH. A known offline peer fails
without launching SSH or falling back to command mode. The paired host supplies
its own interpreter and must have the requested kernel bundle.

The visiting kernel opens `visit.sock` in that directory. Each stream starts
with a versioned JSON line and a reply. The kernel stream then carries ordinary
kernel frames. File reads and writes use separate streams on the same link.

The [mesh](../../native/iroh/src/mesh/mod.rs) authenticates the other endpoint
using a separate ALPN from browser pairing. The
[controller](../../python/runtime/services/mesh/controller.py) checks membership
on every stream, including streams on an existing connection. The
[receiving service](../../python/runtime/services/albedo_visits.py) uses the
host interpreter, bundle and module allowlist. The host supplies the workspace
and the peer name. The requested working directory and transferred files have to
be under that workspace. File transfers accept at most 64 MiB. An interrupted
upload leaves the old file intact. This is not a sandbox. A kernel grant lets
the visitor run code as the host user.

An SSH visit runs the same service inside the staged bridge, on the stdio of the
ssh command. The account may visit any folder and load any plugin its kernel
could import, as before the bridge supervised it. The daemon's promotion reaches
the bridge on a socket it publishes under `~/.albedo-remote/visits/` and removes
with the visit.

An idle visit, paired or over SSH, can
[pass to a child](../../robot-docs/agent-sessions.md#giving-a-visit-to-a-child).
The supervisor keeps the visit's control socket separate from its tool stream.
It reaps the process on disconnect unless the kernel confirms the handoff.

The [manual example](../../native/iroh/examples/kernel_link.rs) uses two
loopback processes. `id` opens or creates a private state directory and prints
the public endpoint ID. `host` takes its own state directory, the visitor ID and
the receiving socket. `visit` takes the visitor state directory, the host ID,
the address reported by `host` and the local socket. The
[test fixture](../../test/fixtures/remote_host/paired.py) handles startup and
cleanup. The daemon serves visits only after you
[enable the mesh](../../docs/mesh.md).

From the repository root in `nix develop`, run the real iroh variant:

```sh
cargo build --locked --manifest-path native/iroh/Cargo.toml --example kernel_link
ALBEDO_TEST_KERNEL_LINK="$PWD/native/iroh/target/debug/examples/kernel_link" \
  python3 -m pytest -q test/harness/remote/{remote_plugin,iroh_visit}_test.py \
  -k 'paired_name or rejected_peer or reject_unavailable'
```

See [the detached kernel](../../robot-docs/kernel.md).
