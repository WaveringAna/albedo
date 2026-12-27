# Use the daemon HTTP API

Use the bearer token and address from local discovery. The canonical
[OpenAPI document](openapi.yaml) defines requests, responses, and bounds.
Generated references group operations for [clients](api-client.gen.md),
[extensions](api-extension.gen.md), and
[daemon transfers](api-internal-transfer.gen.md). These groups do not change
access control. Regenerate them with `go -C cli generate ./internal/daemon`.

## Create, submit, and watch

1. Generate a current UUIDv7 for the session. Send `PUT /sessions/{session_id}`
   with `If-None-Match: *` and a `kind: "new"` request. Retain that identity and
   intent until creation is resolved.
2. Generate a separate UUIDv7 for the input. Send
   `PUT /sessions/{session_id}/inputs/{input_id}` with `kind: "message"` and
   `text`. Acceptance does not mean the turn finished.
3. Open the `GET /events` WebSocket and send a `session` follow for the session.
   Apply a complete reset snapshot before later events. On reconnect, send the
   last delivered generation and sequence as `after_generation` and `after_seq`.
   A reset replaces the old cursor. Never advance a cursor past a rejected
   batch.

The ordinary HTTP scenario in
[`http_consumer_test.py`](../e2e/scenarios/clients/http_consumer_test.py)
exercises creation, identified input recovery, stream reconnection, and history
reconciliation.

## Edit observed configuration

1. Read `GET /sessions/{session_id}/configuration`, retaining its ETag alongside
   the values shown to the user.
2. Send `PATCH` to that URL with `Content-Type: application/merge-patch+json`
   and `If-Match` set to the observed ETag. Omit unchanged fields, and send
   `null` only for nullable fields that the edit clears.
3. Update local state with the returned `resource.value` and `resource.etag`.
   Read `application` to determine whether the desired composition differs from
   the loaded one. Editing configuration does not reload the session.
4. On `412`, show that the observation changed and refresh it. Do not silently
   reapply the edit with a newer validator.

Move a workspace with the same `PATCH /sessions/{session_id}/configuration`
route by sending `workspace` and `family_revision` alongside the observed
configuration validator.

## Recover an uncertain input or action

Retain the original ID and immutable intent when a connection fails. Read the
identified resource before creating another operation. If no receipt is found
and the identity remains admissible, repeat the identical `PUT` with the same
ID. A conflict means that ID belongs to a different intent. Do not silently
replace an expired identity to replay uncertain work.

Inputs use `GET /sessions/{session_id}/inputs/{input_id}`. Compactions use
`GET /sessions/{session_id}/compactions/{action_id}`. A running compaction needs
another receipt read. A completed receipt carries the domain result, which can
report failure even though HTTP admission succeeded. An interrupted compaction
has uncertain effects, so never replay it automatically. Inspect configuration
and context before explicitly requesting new work.

The
[compaction receipt model](../apps/albedo/test/albedo/records/storage/compaction_receipts_test.gleam)
covers identity conflicts, busy sessions, refused terminal writes, and
interruption.
[HTTP API behavior](http-api-design.md#reload-kernel-upgrade-and-compaction)
defines retention and the limits of recovery. Reload and kernel operations have
no durable action receipt, so clients must not replay them automatically.
