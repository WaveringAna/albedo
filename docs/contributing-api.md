# Change the HTTP API

Use this guide when adding an operation or changing API behavior. Read the
[repository instructions](../AGENTS.md) and
[shared contribution rules](../robot-docs/contributing.md) first.

## Choose the contract owner

Keep each kind of information in its canonical document:

| Information                                                       | Owner                                           |
| ----------------------------------------------------------------- | ----------------------------------------------- |
| Routes, methods, parameters, schemas, variants, and bounds        | [OpenAPI](openapi.yaml).                        |
| Ordering, uncertain outcomes, retry rules, and caller obligations | [HTTP API behavior](http-api-design.md).        |
| State owners, durable commits, and lifecycle boundaries           | [API architecture](http-api-architecture.md).   |
| Go operations, decoding, and connection recovery                  | [Client API ownership](client-api.md).          |
| Local discovery, launch, and native services                      | [Daemon lifecycle](daemon-lifecycle.md).        |
| Feature-specific implementation contracts                         | [Robot documentation](../robot-docs/README.md). |

Update the owner in the same change as the behavior. Link other pages to it
instead of copying field or event inventories. Distinguish implemented behavior
from a new requirement. Do not describe a proposed acceptance check as existing
test coverage.

## Define the operation

Name the domain owner before adding a route, and keep each layer in its place:

- HTTP parsing and response mapping belong in daemon adapters.
- Session state belongs in the session actor.
- Durable writes belong on the store owner.
- Extension tables belong with their extension.

Keep daemon protocol compatibility separate from OpenAPI document-format
versions and storage migrations. Review the effect on existing clients when
changing a wire contract.

Edit the OpenAPI operation and shared schemas. Define required, optional, and
nullable fields explicitly, and declare byte limits as well as character limits
where needed. For a streamed response, such as the proxy's, validate the JSON
inside each `data` field, not just the outer string.

A change under `/sessions/{session_id}` also sets `x-albedo-acp-other-clients`
to `refused` when only the editor holding an ACP session's attachment may make
the request, or to `allowed` with an `x-albedo-acp-reason`. See
[ACP ownership](../robot-docs/acp.md#ownership-and-recovery).

Specify the operation's commit point, identity, and recovery rule. Decide what a
caller can establish after losing a response. Do not add automatic retries
around uncertain external effects, and preserve the original intent and ID for
identified retries.

Keep creation provenance separate from mutable session configuration. Do not
reconstruct an old submitted request from a current name, model, or workspace.
Preserve explicit unavailable provenance for older sessions.

For family operations, preserve membership validation and mutation under the
existing owner. Keep workspace intent durable before kernel cleanup. Do not
report a cleanup failure as a rollback of committed state.

## Implement the client boundary

Add a named operation and typed result to the
[Go daemon adapter](../cli/internal/daemon). Keep path encoding, accepted
statuses, capability checks, response bounds, and recovery inside that adapter.
Return typed results to application workflows and typed messages to UI models.
Do not add public generic request helpers or forwarding-only wrappers.

Regenerate all clients from the repository root inside `nix develop`.

```sh
go -C cli generate ./internal/daemon
npm --prefix web run generate
test/quick.sh api-generated web-generated
```

The [daemon generation directive](../cli/internal/daemon/connection.go) runs
[apigen](../cli/tools/apigen/README.md) for the Go client and shared API digest.
It also invokes the pinned `gleam-openapi` for the
[Gleam router, types and codecs](../packages/albedo_wire/README.md). Include the
generated files when their output changes. Use
[`schema_body`](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam) with a
generated decoder when the schema owns request field validation. Keep domain
errors, replay decisions and admission ordering with their owners.

Dispatch a new daemon operation by its generated `albedo_wire_router` route
([wire generator](../packages/albedo_wire/generate.sh)) in
[the server](../apps/albedo/src/albedo/lifecycle/server.gleam). If it needs a
different body budget, use that same constructor in `route_body_limit`. For a
service under `/extensions/`, keep admission and dispatch with the service. See
[routing and outbound calls](../packages/albedo_wire/README.md#route-and-send-requests).

Build a daemon response from the generated `albedo_wire` record and encode it
with the generated encoder, as the `GET /models` and `GET /usage` handlers in
[`http_resources.gleam`](../apps/albedo/src/albedo/http/configuration/http_resources.gleam)
do. Do not write a new `json.object` for a schema that `albedo_wire` already
encodes. Encoders do not truncate, so shorten bounded text before building the
record.

Keep discovery and launch outside the API connection. A failed authenticated
request does not authorize starting or replacing a daemon. Follow
[terminal screen conventions](../robot-docs/tui-contributing.md) or the
[web client contracts](../robot-docs/web.md) when integrating an operation into
a screen.

## Preserve failure boundaries

Use the settings owner and home lock for grouped settings and credential
changes. Keep secrets write-only. Bound replacement documents and recovery
records, reject unsafe destinations or permissions, and keep recovery bytes out
of logs. A committed journal completes publication after failure instead of
undoing it. See
[settings recovery](http-api-architecture.md#settings-crash-recovery).

For login identity, keep secret comparison inside the sign-in service in
[`oauth_flows`](../packages/albedo_sdk/src/albedo_sdk/oauth_flows.gleam). Use
its protected keyed fingerprint rather than a public hash of low-entropy input.
Do not store callback codes or access tokens in admission records. Let the
credentials owner retain resulting accounts.

For live delivery, keep bounded queues before mailboxes and release
subscriptions after disconnect. Capture status, progress, pending ownership, and
cursor together. Advance a client's cursor only after successful delivery. Keep
large arguments and results in bounded content reads rather than per-client
buffers.

## Verify the change

Put each check in the cheapest tier that can observe its defect
([test tiers](../robot-docs/testing.md)). Check identity, admission, and stream
rules against the owning module in process. The
[`openapi_encodings` contract](../robot-docs/testing.md#cross-language-contracts)
round-trips session events through generated Gleam codecs and checks the
daemon's output independently against `docs/openapi.yaml`. Extend the event
generator when adding a variant or field.

Use the shared real-daemon harness only for wiring that exists in the assembled
daemon, and extend an existing scenario where possible. The Go end-to-end suite
validates the real responses it receives against the OpenAPI contract. A
hand-built example does not replace either check.

Exercise the failure modes that the operation introduces:

- For durable mutations, check response loss, same-ID replay, conflicting
  intent, and post-failure state.
- For settings persistence, place real interruption points around the commit
  decision.
- For streams, check reset, stale generations, callback failure, and overflow
  where affected.

Use controlled transport tests for malformed responses and uncertain network
outcomes that a healthy daemon cannot reliably produce. Put parser and
concurrency checks in the cheapest tier that reaches them, and keep the
end-to-end scenario for the wiring. Do not add tests that require exact prose,
Markdown headings, or source indentation.

Run the relevant tests and the repository commit gate. Report what ran and which
failure boundaries remain untested. Link
[existing verification evidence](http-api-design.md#verification) when it helps
a reviewer, but do not treat that list as proof of complete coverage.
