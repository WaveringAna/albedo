# HTTP API architecture

[OpenAPI](openapi.yaml) defines wire shapes.
[HTTP API behavior](http-api-design.md) defines ordering, retry, recovery, and
resource behavior. This document explains the owners and persistence boundaries
behind those operations. [Change the HTTP API](contributing-api.md) states the
contribution requirements.

## State ownership

Session actors, the store transaction connection, the family owner, the settings
lock, and the bounded bus own the daemon state listed below. HTTP handlers call
these owners and project their results.

The runtime passes a generic
[`store.Store`](../packages/albedo_sdk/src/albedo_sdk/store.gleam) handle named
`ledger`. An extension owns the schema it initializes through that handle. A
generic store handle does not transfer domain ownership to the HTTP adapter.

| State                                                  | Implementation owner                                                                                                                                                                                                                 | Commit or lifetime boundary                                                                                                                                                      |
| ------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Submitted creation intent                              | [`session/creation.gleam`](../apps/albedo/src/albedo/session/session/creation.gleam), [registry](../apps/albedo/src/albedo/session/registry.gleam), and [conversation](../apps/albedo/src/albedo/records/history/conversation.gleam) | Canonical submitted intent stays separate from resolved defaults and editable configuration.                                                                                     |
| Input admission, delivery, and turn outcomes           | [`operations.gleam`](../apps/albedo/src/albedo/records/storage/operations.gleam) and [session actor](../apps/albedo/src/albedo/session.gleam)                                                                                        | The store transaction commits consumption with transcript content and turn membership. Live actor state orders execution.                                                        |
| Family membership, child creation, and scoped deletion | [`family.gleam`](../apps/albedo/src/albedo/records/storage/sessions/family.gleam)                                                                                                                                                    | Membership validation and mutation use the family owner.                                                                                                                         |
| Session configuration and workspace intent             | [`session_configuration.gleam`](../apps/albedo/src/albedo/records/storage/sessions/session_configuration.gleam)                                                                                                                      | Desired state commits before runtime changes. Rolling back a database write cannot restore a process that already stopped.                                                       |
| Session watch                                          | [Session actor](../apps/albedo/src/albedo/session.gleam) and [`http_session_stream.gleam`](../apps/albedo/src/albedo/http/sessions/http_session_stream.gleam)                                                                        | A captured cursor belongs to one actor generation and its durable high-water mark.                                                                                               |
| Collection watch                                       | [`bus.gleam`](../apps/albedo/src/albedo/platform/bus/bus.gleam) and [`http_events.gleam`](../apps/albedo/src/albedo/http/events/http_events.gleam)                                                                                   | The bus bounds admission before subscriber mailboxes.                                                                                                                            |
| Settings and credentials                               | [`sdk/settings_store`](../packages/albedo_sdk/src/albedo_sdk/settings_store.gleam) and [settings adapter](../apps/albedo/src/albedo/platform/settings/settings.gleam)                                                                | The home lock coordinates participating readers and durable publication. Runtime application is separate.                                                                        |
| Provider login                                         | [`oauth_flows.gleam`](../packages/albedo_sdk/src/albedo_sdk/oauth_flows.gleam)                                                                                                                                                       | Live listeners belong to the sign-in service, which the daemon passes to its handlers. Admission and terminal records are durable, but a restart does not recreate the listener. |
| Prepared context                                       | [`context_snapshot.gleam`](../apps/albedo/src/albedo/observation/context_snapshot.gleam)                                                                                                                                             | The daemon keeps only the latest immutable prepared snapshot. Observation does not prepare a request.                                                                            |
| Extension data                                         | [Owning extension](../robot-docs/extensions.md#boundaries-to-preserve)                                                                                                                                                               | Each extension owns its validation, permissions, migrations, and deletion behavior.                                                                                              |

[HTTP API behavior](http-api-design.md) defines caller-visible retry, retention,
and failure rules. This table identifies implementation boundaries rather than
repeating those contracts.

Composition discovery runs outside the runtime actor in bounded preparation
workers. Admission reserves capacity for both observations and preparation, so
slow kernel starts cannot occupy every read slot.

### Transport choice

Core live updates flow from the daemon to clients over one multiplexed
`GET /events` WebSocket, while reads and mutations use ordinary HTTP. One socket
carries every follow a client holds. Session follows retain the replay and
bounded delivery design. The [stream contract](http-streams.md) defines
caller-visible reset and overflow behavior.

### Settings crash recovery

Provider and MCP changes coordinate public settings and `creds.json` through a
per-home lock and a durable recovery record. Participating readers finish
committed recovery before reading destination files. Replacement is sequential,
so external filesystem readers do not receive an atomic snapshot across files.
See [persisted settings](../robot-docs/settings.md#persistence-and-recovery).

[`sdk/settings_store`](../packages/albedo_sdk/src/albedo_sdk/settings_store.gleam)
owns the recovery sequence:

1. Under the home lock, the owner recovers a prior committed replacement before
   reading or changing settings.
2. The
   [settings adapter](../apps/albedo/src/albedo/platform/settings/settings.gleam)
   checks `If-Match` and constructs the candidate while retaining unrelated
   sections. It resolves secret-source conflicts and validates the candidate
   before publication.
3. The store encodes and validates destination documents. It writes their
   replacement bytes into the private `.settings-recovery` record, then syncs
   the home directory. Writing and syncing that record is the commit decision,
   before any destination replacement.
4. Recovery replaces destination files sequentially through
   [`albedo_file.write_private`](../packages/albedo_file/src/albedo_file.gleam).
   Each write uses a private temporary file with mode `0600`, syncs the bytes,
   and renames the file. Recovery then syncs the home directory.
5. The owner removes the recovery record and syncs the directory before
   returning the completed change.

Before the durable commit decision, destination files remain unchanged. After
that decision, recovery completes the replacements rather than undoing them. The
record holds replacement bytes, so recovery does not depend on an earlier
temporary file surviving. Recovery errors fail the settings operation or
startup. A participating reader must not read destination files after failed
recovery. The lock and recovery boundary ensure that those readers see a
consistent group of files.

Runtime application follows persistence. A post-commit application failure
reports the saved desired state and the application failure without claiming
that persistence rolled back.

The
[settings contribution rules](contributing-api.md#preserve-failure-boundaries)
require bounded private recovery data and explicit crash-point tests. Those
requirements do not imply that every interruption point has been tested.
[`settings_model_test.gleam`](../apps/albedo/test/albedo/platform/settings/settings_model_test.gleam)
includes an interrupted publication that the next read finishes.

### Durable facts

Creation provenance, input decisions, workspace intent, and login admission are
durable. Their owning migrations run before session admission. An older session
without submitted provenance remains usable but cannot prove that it matches a
retried creation request. The
[creation contract](http-sessions.md#creation-forks-and-children) describes that
distinction.

Login comparison uses protected secret material inside the sign-in service. Its
admission records do not contain callback codes or resulting access tokens. The
[login contract](http-api-design.md#models-workspaces-hosts-and-provider-login)
describes restart and retention behavior.

## Related guides

- [Change the HTTP API](contributing-api.md) sets requirements for ownership,
  secrets, recovery, and validation.
- [Persisted settings](../robot-docs/settings.md) describes settings groups and
  application.
- [Runtime](../robot-docs/runtime.md) covers composition and resource lifetime.
- [Durable operations](../robot-docs/operations.md) covers admission and
  receipts.
