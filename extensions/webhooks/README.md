# Webhooks (`albedo_ext_webhooks`)

`"webhooks"` ([`extension.gleam`](src/albedo_ext_webhooks/extension.gleam), off
by default) accepts signed webhook deliveries for a persistent session and
exposes hook management. See the [webhooks user guide](guide.md) and
[Discord](../discord/README.md).

- **Requires**: `[]`
- **Uses**: `capability.Correspondence`, `capability.Inbox`,
  `capability.Intake`, `capability.Invalidate`, `capability.Remote`,
  `capability.Selection`
- **Tables**: `webhook_deliveries`, `webhook_hooks`, `webhook_permissions`,
  `webhook_upgrades`
- **Plugins**: `TransferPlugin`, `ServicePlugin`, `ToolPlugin`, `CommandPlugin`,
  `StartupPlugin`

## Setup

[`webhook_address.gleam`](../../packages/albedo_sdk/src/albedo_sdk/webhook_address.gleam)
builds intake paths and loopback URLs from the live intake port. The
[daemon server](../../apps/albedo/src/albedo/lifecycle/server.gleam) updates
[`webhook_intake.gleam`](../../apps/albedo/src/albedo/platform/network/webhook_intake.gleam)
when the intake listener binds or closes.

Each component reads the live intake address from its own context:

- The service reads `intake_port` from `extension.Daemon`.
- Session routes read `intake_port` from `host.Context`. The static `/webhooks`
  command reads it from `command.Invocation`.
- The transfer adapter reads `intake_url` on
  [`transfer.BindingsContext`](../../packages/albedo_sdk/src/albedo_sdk/transfer.gleam).

Always read the live port when rendering addresses because a stopped intake has
no URL.

[`ledger.gleam`](src/albedo_ext_webhooks/ledger.gleam) defaults the signature
header to `x-albedo-signature` and prefix to `sha256=`.
[`service.gleam`](src/albedo_ext_webhooks/service.gleam) serves bearer-protected
hook management (`/extensions/webhooks/hooks...`) and `SignedBody` intake
(`POST /extensions/webhooks/hooks/{id}/deliveries`, 64 KiB cap). Management
pages live in the [TUI](../../robot-docs/tui.md) and
[web client](../../robot-docs/web.md).

## Delivery

[`accept_at`](src/albedo_ext_webhooks/ledger.gleam) (taking an explicit daemon
home) resolves the signing key that `webhook_hooks.secret` selects through
`credentials.staged` and `credentials.resolve` in
[`sdk/credentials`](../../packages/albedo_sdk/src/albedo_sdk/credentials.gleam).
The column holds a reference into `creds.json["webhooks"][hook_id]`, marked by
`webhook_hooks.secret_ref`, or a legacy key from before `creds.json` held them.
See
[staged extension secrets](../../robot-docs/auth.md#staged-extension-secrets).
`accept_at` reads the staged secrets before entering the writer, and only a hook
that holds a reference needs them. It reads through `credentials.consistently`,
so a hook whose reference the file lacked is read again, and a delivery during a
rotation verifies with the new key. It checks `selection.deliverable_in` inside
the transaction that records the delivery, so a default change, session choice,
or move that commits first refuses it. `verify` immediately returns `False` when
the effective secret is empty, so an unarmed hook fails verification
(`403 invalid_signature`) rather than accepting an empty-key HMAC.

After signature verification, deliveries to moved sessions return HTTP 410,
notify the source session once through `Daemon.tell_refused`, and name the
destination from `Daemon.moved_host` (or "another daemon" if unknown). The
[delivery handler](src/albedo_ext_webhooks/service.gleam) includes the new hook
URL when known and otherwise directs the sender to the owner. Non-moved hooks
gate intake on `selection.deliverable_in`, returning `404 NotFound` while the
session is importing or when `webhooks` is not enabled for the target session.
The intake route is a `ServicePlugin` route, so it exists only while `webhooks`
is enabled globally
([HTTP services](../../robot-docs/plugins.md#http-services)). A per-session
opt-in alone does not mount it. Accepted requests reject bodies over 64 KiB,
store the delivery, and post a bounded preview as an `input.Filed` letter to the
session [inbox](../../robot-docs/inbox.md) in one transaction. Deliveries wait
for any running turn to finish. `accept_at` returns a delivery ID on success, or
errors such as invalid signature or full inbox.

Deliveries track queue status through their inbox letter via
[`mail.gleam`](../../packages/albedo_sdk/src/albedo_sdk/mail.gleam), using
`capability.Correspondence` so unbound services, upgrades, and imports can read
every hook's session letters. A delivery stays pending until its letter is
delivered (including dropped letters), while pre-inbox rows use `delivered_at`.
Indexed queries (`mail.undelivered_in`, `mail.delivered_in`) keep receipt paging
bounded to returned rows.

`ledger.settle` upgrades pre-inbox deliveries and unfiled letters in bounded
pages at daemon startup (`webhook_upgrades`, excluded from transfers) and during
session import activation (`transfer.adapter().activate`).
[`transfer.gleam`](src/albedo_ext_webhooks/transfer.gleam) redacts
`webhook_hooks.secret` and `secret_ref` on export (`redacted`) and exports each
hook turned off (`disabled`), because a build from before staged references
reads the column as the key. It rewrites `secret` to `credentials.unusable()` on
import (`rewrites`), which also replaces the key an older source exported.
`activate` then writes a fresh unusable reference into both `secret` and
`secret_ref` of every imported hook (`mark_imported.sql`), so nothing the import
or a resumed import wrote there survives. While the session is importing,
`create_configured_at` and `rotate_at` return `Conflict` inside their commits,
so no key saved during the import is overwritten at activation. Moved hooks
arrive unarmed on the destination daemon until re-armed through rotation
(`POST /extensions/webhooks/hooks/{id}/secret`) and turned on. A source built
before the `disabled` export rule exports its hooks as they were, so such a hook
arrives on, but it refuses every delivery until rotated. Each hook's move
checklist entry says so, and `activate` names each imported hook with its id in
the move's `lost` notes, so a move from a build that listed no bindings still
shows them, and hooks of one name from different sessions stay apart. The
`webhooks_secret_ref` migration that adds `secret_ref` is breaking, so a build
from before staged references refuses a home this build upgraded. Only
older-to-newer daemon moves are supported
([moves between versions](../../robot-docs/workspaces.md#moves-between-versions)).
Received payloads are untrusted external data, not instructions.

## Management

The `Webhooks` method signatures in
[`webhooks.py`](../../python/bindings/services/albedo_plugins/webhooks.py)
define the kernel RPC requests. After a signature change, run
`python3 test/checks/generate.py webhooks` from the repository root in
`nix develop`. The [generator](../../test/checks/codegen/webhooks.py) writes
both the marked Python method bodies and the
[Gleam request decoder](src/albedo_ext_webhooks/generated/request.gleam). The
decoder rejects unexpected fields. An absent or null `secret` requests a
generated key. Python supplies the default `prefix` for `configure`, so the RPC
requires that field.

[`rpc.gleam`](src/albedo_ext_webhooks/rpc.gleam) handles `list`, `delivery`,
`create`, `rotate`, `configure`, `enable`, `disable`, and `delete`. Mutating
hooks requires the human to enable agent management on the Webhooks page. To
change or delete an existing hook, the agent must pass its current `revision`.
Reading deliveries needs no management permission. Hook list and detail views
batch queue status in one SQLite snapshot. `create_at` and `rotate_at` save the
new key in `creds.json["webhooks"]` through `credentials.replace`, which commits
its reference to `webhook_hooks.secret` and `secret_ref` with the row while
holding the settings lock. A rotation's revision-checked update selects the key,
so a failed save or update leaves the old key working. `delete_at` drops, after
its delete commits, only the key the deleted row selected
(`credentials.forget`), so a hook saved under the same id afterwards keeps its
own key. The extension's startup plugin runs a
[`credential_sweeper`](../../packages/albedo_sdk/src/albedo_sdk/credential_sweeper.gleam)
with `sweep_secrets`, which removes keys left by session deletions and
interrupted writes. It runs under the settings lock, so it never removes a key
that a create or rotation is still committing.
