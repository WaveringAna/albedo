# Extension HTTP behavior

This reference describes caller-visible behavior for selected extension
services. It is not an exhaustive extension inventory. [OpenAPI](openapi.yaml)
defines supported routes and schemas. [HTTP API behavior](http-api-design.md)
defines common HTTP rules.

Extension management stays under `/extensions/{extension_name}`. These routes
are not aliases for core commands. The extension owns validation, persistence,
permissions, and typed domain results. Enabled routes and action descriptors are
discoverable through the server and session catalog.

HTTP bearer clients are human operators. Internal model callers use the same
domain operations with trusted caller context supplied by the runtime. A JSON
`role`, `caller`, or session ID cannot grant human permission. Page descriptors
cannot delegate core shutdown or global credential management. Disabling a
service returns `404` for its HTTP routes.

Extension lists use common pagination and may include optional `page` and
`glance` render hints. Each editable row includes `resource`, containing its
URL, value, and observed `etag`.

Work, paperclip, and schedule item reads return canonical item representations.
Hook and linked-group reads include runtime observations alongside a separate
`view=configuration` resource for edits, matching the session configuration
convention. The `view=configuration` validator covers only the complete
configuration representation, not changing runtime observations.

Mutation responses contain `resource` and `notification`. The `notification`
object has `state: "not_requested"|"queued"|"failed"`, with nullable safe `code`
and `detail`. Multiple targets use `notifications`, with one result per target.
Creates return `201` with `Location`, edits return `200`, and deletes return
`200` when reporting a deleted resource or notification outcome (or `204`
otherwise). A committed ledger edit remains successful if notifying an agent
fails.

Secret-generating `POST` operations have no automatic retry after response loss.
The caller reads the resource and explicitly rotates if the secret was lost.

## Personas

The
[persona service](../extensions/personas/src/albedo_ext_personas/service.gleam)
imports explicit Markdown files into an immutable catalog. Workspace entries
shadow global entries with the same filename-derived ID. Discovery does not read
source files or change existing sessions. See
[personas](../extensions/personas/README.md) for authoring and limits.

Import requires `If-None-Match: *` for a new or archived head, or the observed
detail `If-Match` to replace an active head. Invalid input writes nothing, and
an unchanged import retains its revision. Import returns `200` and an ETag, so
do not automatically replay it after losing the response. Archive uses the exact
scope and its observed validator, returns `204`, and preserves pinned revisions.
Export returns standalone Markdown with included blocks flattened into its body.

Creation accepts resolved `prompts` and an independent `assistant_name`, not a
persona ID. Human selectors load catalog definitions first and submit prompt
values. Applying preset model and effort defaults sends explicit ordinary
fields, and core does not infer settings from prompt sources. Sessions pin the
content before admission. Forks retain checkpoint snapshots, whereas ordinary
children do not inherit prompt overrides. Resumes and transfers do not consult
catalog heads. Responses expose bounded prompt metadata, not instruction bodies.

An idle conditional session configuration `PATCH` can replace or clear prompts
and assistant attribution independently. Main prompt text replaces the legacy
prompt-file path, while compaction-only or identity-only settings keep legacy
main loading. Model bindings expose read-only `personas.list` and
`personas.load`, plus explicit prompt-file loading, without catalog mutation.
Those read-only bindings are not a sandbox against a caller with unrestricted
host database access. See [prompt values](../robot-docs/prompts.md) and
[session settings](../robot-docs/settings.md).

## Work

Work operations are scoped by the invoking workspace's linked group. The
creation workspace and parent are immutable after creation. Deletion refuses an
item with children. Item edits and deletion use the observed `If-Match`.

The [work service](../extensions/work/src/albedo_ext_work/service.gleam) owns
these operations. OpenAPI defines writable fields, state variants, and text
bounds.

Human mutations can name `notify_session_id` to queue the existing user-change
note. Results distinguish ledger commit from note delivery. Models retain their
workspace-scoped create, read, update, and delete operations through trusted
internal bindings. Work pages preserve linked-workspace labels and pending-work
glances.

The CLI accepts `/work add <title>`, `/work edit <id> <title>`,
`/work status <id> <status>`, and `/work remove <id>` alongside page forms.
These shortcuts invoke the page's declared HTTP actions. Removal asks for
confirmation. Targeted shortcuts fetch the item even when it is outside the
first list page and retain its ETag through confirmation.

## Paperclips

The paperclip ledger is global. The original topic, title, message, suggestion,
and origin remain immutable. Human review can acknowledge, reply to, resolve,
dismiss, or delete an item under its observed validator.
[Paperclips](../extensions/paperclips/README.md) and the
[service implementation](../extensions/paperclips/src/albedo_ext_paperclips/service.gleam)
describe the owners. OpenAPI defines the request and resource fields.

Humans `PATCH` status to `acknowledged`, `resolved`, or `dismissed`, or supply
`reply`. A reply acknowledges the item and attempts a note to its filing
session, and the reply stays saved even if notification fails. `PATCH` with
`reply` cannot also set `resolved` or `dismissed`. Human resolution can include
a resolution note without changing the original message. `DELETE` removes the
item and requires `If-Match`.

Models can file, list, and resolve still-open or acknowledged items with a
nonempty resolution. A model's resolving session comes from trusted runtime
context, and a model cannot overwrite human terminal decisions. All edits use
`If-Match`. Listings use newest-first cursor order and global glances.

The CLI accepts `/paperclips acknowledge <id>`, `/paperclips reply <id> <text>`,
`/paperclips resolve <id> [note]`, `/paperclips dismiss <id>`, and
`/paperclips remove <id>` through the same declared actions as page forms.
Removal asks for confirmation. A stale ETag returns a conflict without retrying
the mutation.

## Questions

The questions ledger holds the question sets a session asked.
`GET /extensions/questions/sessions/{session_id}` lists the sets that session
asked the human, open ones unless `status=all`. Humans settle a set with POST
`/extensions/questions/sets/{set_id}/answer` or `.../dismiss`. A request may
carry the `revision` it read, and a `via` naming the client, which the answer
the session reads repeats. A stale revision or an already settled set is 409. A
set addressed to an agent is 403. Settling posts the result to the asking
session's inbox in the same transaction. Do not retry a settling POST after
response loss. Read the set instead. [Questions](../robot-docs/questions.md)
describes the owners and the accepted answer forms. OpenAPI defines the request
and resource fields.

## Web search

The global provider order controls which web-search providers the model tries.
It lives in `extensions.json`. Items carry name, label, 1-based position, and
whether the provider is tried. `POST` takes
`{"change": "up" | "down" | "toggle"}`. A move past either end leaves the order
unchanged. An unknown name returns `404`.

## Ask

`/extensions/ask/attention` orders the profiles that score lines, with the same
items and changes as web search. `/extensions/ask/embeddings` lists the profiles
that embed text, and `POST` takes `{"model": "..."}` to use one or
`{"model": null}` to stop. The model embeds a word before it is saved. One that
cannot is `422` with `embedding_failed`, and the earlier choice stays.

## Schedule

Scheduling is session-scoped. Once jobs cannot repeat, while recurring jobs and
heartbeats require a repetition interval. Item patches and deletion use the
observed `If-Match`.

A prompt-only edit preserves the next delivery time, while changing the delay
resolves the next time from commit time. OpenAPI defines the fields and interval
bounds. The
[schedule service](../extensions/schedule/src/albedo_ext_schedule/service.gleam)
owns validation and updates.

Once jobs disappear after durable delivery. Once and recurring prompts enter the
durable inbox and steer a running ordinary turn at its next step. Exclusive
turns do not admit steering inputs. See
[inbox delivery](../robot-docs/inbox.md). Heartbeats skip busy sessions. A
daemon restart resumes the schedule without replaying every missed interval.
Session deletion removes its jobs.

## Linked workspaces

`GET` requires `workspace` and returns its complete group with bounded remote
presence facts, paged where necessary. The configuration view returns membership
and revision without remote presence facts.

Writes are human-only and never delete work or memory:

- `POST` uses the observed configuration URL, its `If-Match`, and
  `other_workspace` plus `other_etag` from the other group's configuration read.
  The owner checks both groups, merges them in one commit, and returns `412` if
  membership on either side is stale.
- `DELETE` uses the configuration URL plus `member`, checks at commit time that
  the member belongs to the observed group, and splits that member into its own
  group.

Responses report notifications to affected open sessions separately from the
committed group change. `notification_count` covers all targets. The response
includes up to 200 outcomes and sets `truncated` when the list reaches its count
or byte bound.

## Webhooks

A hook targets one session, and its target is immutable. Editable configuration
has a separate validator from changing delivery observations. Creation and
rotation return a secret only in that operation response. Stored secrets do not
appear in ordinary reads, logs, or stream events. Rotation and configuration
changes use the observed `If-Match`.

OpenAPI defines configuration fields, input bounds, and secret-generation
requests. [Webhooks](../extensions/webhooks/README.md) links the signature and
delivery owners.

Permission reads return `false` when no setting exists. `PATCH` accepts explicit
`agent_manage`, with omission retaining its value. Only humans can grant
`agent_manage`, and agent management remains restricted to that agent's target
session. Turning management off does not disable hooks or prevent reading that
session's own accepted delivery payloads. Hook edits use the caller's observed
revision rather than fetching a fresh revision right before the write, which
could overwrite a stale screen.

Incoming delivery `POST` has a 65,536-byte raw-body limit. It requires the
configured HMAC-SHA256 signature and never accepts a bearer token instead. The
default header is `X-Albedo-Signature` and the default prefix is `sha256=`.
Missing or invalid signatures return `403` without a daemon bearer challenge.
Optional `X-Albedo-Event-Id`, at most 128 bytes without newlines, deduplicates
by hook, ID, and body hash, and a changed body under that ID returns `409`.

Acceptance stores the delivery and its durable inbox entry together, then
returns `202` with `delivery_id`. A full target inbox returns `429`, and unknown
or disabled hooks return `404`. The pending bound is 1,000 per session.

Delivery lists accept `state=pending|delivered|all`, defaulting to `all`, and
use common pagination. Metadata contains ID, hook ID, target session, receipt
and delivery timestamps, attempts, and latest deferral reason. Direct delivery
reads add `payload: { "encoding": "utf8"|"base64", "data": ... }`. Both direct
and by-hook historical reads remain available after hook deletion. Payloads are
external data and carry no instruction authority.

Deleting a hook retains accepted deliveries, while deleting the target session
removes its hooks and inbox. When exposing webhook intake through a reverse
proxy, allow only the signed `POST` method and block management `GET` on the
same path.

## OpenAI proxy

The optional proxy uses an OpenAI-compatible envelope, including JSON and
streaming responses. For Chat Completions, the caller supplies the history, so
the proxy keeps no agent sessions. It saves only each tool-calling turn's
provider output, which the first call id names, so a later request replays it;
see [proxy state](../extensions/proxy/README.md#state). Its format and body
bounds override platform conventions for those routes.

The supported request subset and provider translation belong to
[the proxy contract](../extensions/proxy/README.md#translation) and the
[proxy implementation](../extensions/proxy/src/albedo_ext_proxy/extension.gleam).
User images must be base64 data URLs, because remote image URLs are not fetched.
Unknown top-level fields are ignored and logged at debug level. Invalid values
of supported fields return a proxy-format error.

Text and reasoning stream as `delta.content` and `delta.reasoning_content`. Tool
calls stream as they arrive: a call's first chunk names its `id` and function,
and later chunks add argument fragments, as
[proxy streaming](../extensions/proxy/README.md#streaming) describes. Provider
failure sends an error chunk before termination, or a JSON error for a
nonstreaming request. The proxy uses daemon bearer authentication. An operator
may explicitly enable anonymous loopback access, and that policy never grants
access to core or other extension routes.

### ACP relay

`GET /extensions/proxy/v1/models` lists shared ACP models separately in `acp`.
Use them only with the [ACP relay](../extensions/proxy/README.md), not with Chat
Completions. Upgrade `GET /v1/acp` on `albedo proxy` to a WebSocket with the
proxy key. On the daemon, `GET /extensions/proxy/v1/acp` requires its bearer
token even when anonymous access is on. Neither endpoint accepts a browser
origin. Closing the socket stops the agent. If the connection breaks, do not
assume a prompt failed or send it again automatically.

## Related guides

- [API overview](http-api-design.md)
- [Session lifecycle and recovery](http-sessions.md)
- [HTTP streams and recovery](http-streams.md)
- [Change the HTTP API](contributing-api.md)
