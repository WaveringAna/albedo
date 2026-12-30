# Provider requests

The daemon records provider attempts separately from the conversation
transcript.
[`requests.gleam`](../apps/albedo/src/albedo/records/storage/requests.gleam)
owns the row schema, prefix hashing, recording, and queries.
[`sdk/request_history`](../packages/albedo_sdk/src/albedo_sdk/request_history.gleam)
owns the `Prefix` value type and the selection of a session's latest completed
turn. These records support usage and cache analysis. They do not store request
bodies.

## Turn stream metrics

When [metrics are enabled](../docs/daemon-lifecycle.md#prometheus-metrics),
[`provider_attempt.run`](../apps/albedo/src/albedo/agent/model_loop/loop/provider_attempt.gleam)
counts each Turn call to `upstream.stream`, including each retry. Account
rotation and socket resends inside a call share its attempt. Auxiliary requests,
proxy traffic and external agents are outside this population. The only protocol
labels are `api_protocol="responses"` and `api_protocol="chat_completions"`.
They identify API compatibility.

- `albedo_session_model_attempt_starts_total` counts calls that reached the
  stream after publication, restart and cache checks.
- `albedo_session_model_attempts_in_flight` counts tracked calls with live
  owners. A killed worker leaves its start without a terminal observation.
- `albedo_session_model_attempt_outcomes_total` counts the result after the
  restart gate with `outcome` of `success`, `cancelled` or `error`. The `text`
  label records whether the loop saw nonempty text, including before failure.
- `albedo_session_model_first_text_duration_seconds` measures monotonic time
  from stream start to the first nonempty `TextDelta` before publication checks.
  Thinking, tool arguments and textless calls contribute no sample. This
  measures receipt at the loop. It cannot establish browser delivery or provider
  token timing. Buckets end at 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60, 120,
  300 and 600 seconds, plus infinity.
- `albedo_session_model_first_head_duration_seconds` stops at the first
  `Responded` event the loop receives. A refusal may precede success on a
  different account. This is not the first byte on the socket. The
  [HTTP transport](../packages/albedo_model_stream/src/albedo_model_stream/http.gleam)
  can withhold a head while trying recovery. A stream without that event
  contributes no sample.
- `albedo_session_model_attempt_duration_seconds` ends at the observed result
  after the gate, including errors, cancellations and tool-only successes. First
  head and full attempts use the same protocol labels and buckets as first text.
- `albedo_session_model_retries_total` counts numbered Turn attempts after the
  first that reach the stream, including resumptions. A new request with a fresh
  retry budget is not itself a retry.
  `albedo_model_retry_backoff_duration_seconds` measures the actual wait for
  [Turn retries](../apps/albedo/src/albedo/agent/model_loop/loop/retry.gleam).
  Cancellation can end a wait early and prevent the next attempt entirely.

See [Prometheus metrics](metrics.md) for registry limits, dropped attempts,
preparation, sizing, tool calls and the lifetime of a whole turn.

## Account rotation

[`rotation.upstream`](../packages/albedo_sdk/src/albedo_sdk/rotation.gleam)
passes the `Limited` summary from the final attempt to the provider's `explain`
callback. Explanations can show the reset time and the next account without
marking the same limit again. After a brief-limit backoff, the pool selects from
the accounts available at the end of the wait. See
[credential selection and renewal](auth.md#stored-credentials-and-renewal).

## What a row holds

A row identifies the session, request kind, profile, provider, account when
known, model, timing, outcome, and optional status and error. It can also
contain reported usage, cost, stream observations, and response identifiers.
Kinds include turn, summarizer, background, title, and side calls. `outcome`
bounds HTTP and provider error details to 2,000 text scalars before adding a
truncation marker. See
[`Call`, `outcome`, and `record`](../apps/albedo/src/albedo/records/storage/requests.gleam).

For OpenAI-compatible failures, the
[refusal decoder](../packages/albedo_model/src/albedo_model/refusal.gleam)
prefixes the message with unrecognised names such as `[audio_not_ready]`. It
keeps short ASCII identifiers, not arbitrary values. Without a readable message,
the decoder falls back to the HTTP body or the
[Responses event](../packages/albedo_openai/src/albedo_openai/responses.gleam)
so a backend's own error format stays visible.

A turn an [external agent](acp-client.md#usage-and-context) runs sends no
request of Albedo's. Each prompt the agent answers is still one `turn` row, and
each summary it writes one `summarizer` row, with provider `acp:<executable>`,
the tokens the agent reported, no cost, and a prefix identity that matches no
request Albedo builds.

`record` returns a result, so a storage failure can prevent a row from being
recorded. A row starts with a null transcript sequence. `attach_in` can attach
it after the transcript row commits. Reported cost contributes to session spend
in the same transaction as the insert, so if either write fails, neither is
kept. Missing cost adds nothing.

## Prefix identity

[`prefix`](../apps/albedo/src/albedo/records/storage/requests.gleam) hashes the
instructions and tool definitions as the request head. It records the projected
input count and, when projection replaces history, the count replaced and a hash
of the replacement. `direct_prefix` describes calls outside session projection
without a replacement identity. When projection preserves the original inputs,
the model loop reuses their rendered history for both prefix tracking and the
provider request. These hashes help compare requests without storing their
bodies. They do not prove a provider cache hit.

`input_chain_from_head` starts the chain with the bytes of the hex head hash.
The model loop reuses the prepared head when it describes the same instructions
and tools. Calls given separate prefix metadata derive the chain from the
request they send.

## Kept conversations

A provider can keep a conversation and take only its new input
([`types.Thread`](../packages/albedo_model/src/albedo_model.gleam)). The model
loop asks for that only on an upstream that sets `Upstream.keeps_threads`, which
only [`albedo-proxy`](../extensions/albedo_proxy/README.md) does. The Anthropic
wires can also continue a thread, but only the proxy asks them to. No other
Responses wire honours the option: the proxy asks every upstream for a thread,
so a shared encoder that did would store conversations at OpenAI.

When a turn's stream completes and the provider kept it, the turn's row saves
the thread id, how many inputs it holds, and a SHA-256 over the request head,
every input and the reply (`requests.kept`). `requests.thread` continues it when
the session's last completed turn is that row, on the same profile, endpoint,
account and model, the next request's first inputs hash the same, and only new
user input and tool results follow. Anything else starts over with the whole
input. Folds, rewinds, dropped media, and changed prompts or tools need no case
of their own, since each changes the hash. The rows move with a session.

An effort change continues, because every request sends its own effort. It does
not keep Anthropic's prompt cache: Anthropic
[invalidates cached messages](https://docs.claude.com/en/docs/build-with-claude/prompt-caching)
when the effort changes, on every route.

The hash covers the history before old pictures are trimmed to the model's
limit. The proxy trims its own copy when it sends it on.

Only a turn's own call asks for a thread. The call reported to extensions
carries none, so a request derived from it cannot join the conversation.

## Reading requests and usage

[`page`](../apps/albedo/src/albedo/records/storage/requests.gleam) reads session
rows with an ID cursor and time filter. `requests.last_turn` reads the latest
completed turn row whose transcript sequence is attached, with the background
calls that repeated its prefix. It selects that turn through the same statement
as the narrower `request_history.last_turn` that extensions use, which reads it
through core's `Requests` operations
([core table operations](extensions.md#core-table-operations)). The
[session HTTP handler](../apps/albedo/src/albedo/http/sessions/http_sessions.gleam)
exposes the request listing. The
[usage-hours migration](../apps/albedo/src/albedo/records/storage/migrations/usage_hours.gleam)
defines an insert trigger that aggregates calls, errors, and token counts by
hour, profile, provider, account, model, and kind. See [quota](quota.md) for
separately polled provider readings.

## Usage totals

[`usage_hours.summary`](../apps/albedo/src/albedo/records/usage/usage_hours.gleam)
reads hourly aggregates into day totals and per-profile, provider, account, and
model summaries. It reports when its model or account lists are truncated. Day
totals include all matching aggregate rows, including rows omitted from those
lists. These are totals of recorded usage, not an independent measurement of
provider billing.

## Token counts

`Upstream.count` is a provider's own count of the input tokens a request would
take, asked of its count endpoint, or `None` for a route that has none. Nothing
estimates a count in its place. The SDK runs count and stream under the same
resolved outbound route, including any credential lookup made for the request.
[`sdk/token_count`](../packages/albedo_sdk/src/albedo_sdk/token_count.gleam)
posts the body the provider extension encoded and reads the number at the path
its `Endpoint` names. A refusal comes back as the provider's own error. Each
endpoint defines what a refusal means, and those two states are remembered
apart. `NotFound` marks the route absent for a day on a 404 or 405, and
`AnyRefusal` marks it absent on any refusal for a credential the endpoint is not
documented to take. Either way, an endpoint that has not answered a count is
left alone for an hour when the connection fails: a server without the route can
hang up on a long request before its 404 is read.

Providers use these count endpoints:

- OpenAI profiles that speak Responses ask `/responses/input_tokens`, and
  Mistral asks the same path with its history bridged to Responses items.
- Anthropic API keys ask `/messages/count_tokens`. A Claude subscription asks
  the same path on `api.anthropic.com` in Claude's identity encoding, with its
  billing block's placeholder digits and `AnyRefusal`.
- Vertex asks the model's `:countTokens` with the Gemini contents, system
  instruction, and tools.
- [Google AI Studio](#google-ai-studio-wire) uses the native Developer API's
  count wrapper.
- Bedrock asks `CountTokens` on `bedrock-runtime` with a Converse input or
  Claude's InvokeModel body, signed over the exact body with the
  [`aws_sigv4`](workspace-packages.md) package.

Codex, GitHub Copilot, OpenCode Go, OpenCode Zen, and Perplexity count nothing,
and each states why where its upstream is built.

## Google AI Studio wire

The [Google AI Studio extension](../extensions/google_ai_studio/README.md) uses
Gemini's `streamGenerateContent` and `countTokens` routes over `albedo_gemini`
with `x-goog-api-key` authentication, omitting signed thinking parts and sending
placeholders for native thought signatures on replay.

## Image generation

The [Codex image driver](../extensions/codex/README.md) and
[imagegen extension](../extensions/imagegen/README.md) do not record image
generation calls through `requests.record`, so request listings, recorded spend,
and usage totals exclude image generation even when quota or billing applies.

## Messages content blocks

Messages refuses an empty text block. Both Anthropic Messages encoders, the
shared
[request encoder](../packages/albedo_anthropic/src/albedo_anthropic/request.gleam)
and [Claude's](../extensions/claude/src/albedo_ext_claude/wire.gleam), build
their content from
[`albedo_anthropic/content`](../packages/albedo_anthropic/src/albedo_anthropic/content.gleam),
whose opaque blocks cannot hold an empty block. `content.text` produces no block
for empty text, and `content.recorded` drops empty text blocks recorded by a
stream when native replay sends the rest of a turn's blocks back as they were
read.

Native replay is validated against the transcript first, so signed and redacted
thinking and matched tool calls stay native. An input with no block adds no
message, and a tool result with no content becomes the empty string. Stored
history is not rewritten.

An input's cache mark goes on the last block it encodes. `content.marks_tail`
decides whether a request's last input carries one, for both the encoders and
their `cache_marks`, so the marks recorded by the ledger match what the body
sends.

## Responses system prompt

A Responses request carries the system prompt as a `developer` message at the
start of `input`, and sends no top-level `instructions`. GPT-6.2 and later
models place `instructions` after the input. A prompt sent there moves on every
turn, falls outside the cached prefix, and is billed in full on each request.
The leading message keeps it in the prefix. An empty prompt sends no message.

The [request encoder](../packages/albedo_openai/src/albedo_openai/request.gleam)
does this for every route built on it, including GitHub Copilot and OpenCode Go.
The [Codex wire](../extensions/codex/src/albedo_ext_codex/wire.gleam) sends the
whole prompt as that one message. The start every session shares
(`shared_instructions`) is then a common prefix of its text, so the prompt needs
no split. Chat Completions keeps the prompt in its leading `system` message. Do
not move the prompt back into `instructions` for caching. Use `instructions`
only for guidance that applies to one request.

Two paths still send `instructions`. The
[count body](../packages/albedo_openai/src/albedo_openai/count.gleam) does
because counting caches nothing, and Mistral's count endpoint shares that body.
Perplexity's
[Agent API wire](../extensions/perplexity/src/albedo_ext_perplexity/wire.gleam)
also uses its own `instructions` field.

## Encrypted reasoning

After [seven days](sessions.md#encrypted-replay-expiry), the daemon can remove
`encrypted_content` from a Responses `reasoning` item. It keeps values shorter
than 128 bytes, including the proxy's response references. It does not strip
`compaction` items, signed thinking blocks or other provider fields.

The
[Responses encoder](../packages/albedo_openai/src/albedo_openai/replay.gleam)
omits items marked `albedo_expired` and drops the provider `id` on following
messages and function calls until the next reasoning item or input boundary. It
keeps `call_id` so results still pair with their calls. The stored summaries
remain available for compaction. Expiry changes the request prefix and may cost
a cache hit or a full history resend.

## Tool call replay

A provider can stream tool-call arguments that are broken JSON or not a JSON
object. The tool refuses the call, and the transcript keeps the call and that
result. Every encoder replays such arguments as an empty object, so a backend
that checks them does not refuse each later request in the session. Arguments
that are a JSON object within the backend's argument size limit are sent
unchanged, and the stored replay is never rewritten. The OpenAI-compatible
encoder also sends `"{}"` for arguments longer than the 1 MiB limit that the
Responses backend accepts.

- The OpenAI-compatible
  [request encoder](../packages/albedo_openai/src/albedo_openai/request.gleam)
  sends `"{}"` through
  [`replay.repair`](../packages/albedo_openai/src/albedo_openai/replay.gleam)
  for Chat Completions, Responses, and the chat-to-Responses bridge.
  Perplexity's
  [wire](../extensions/perplexity/src/albedo_ext_perplexity/wire.gleam) uses the
  same repair.
- The Messages
  [`tool_use_block`](../packages/albedo_anthropic/src/albedo_anthropic/request.gleam)
  and Bedrock's
  [Converse wire](../extensions/bedrock/src/albedo_ext_bedrock/converse_wire.gleam)
  send empty input.

## OpenAI-compatible server errors

The [refusal decoder](../packages/albedo_model/src/albedo_model/refusal.gleam)
classifies `server_error`, `service_unavailable_error` and
`vector_store_timeout` as `Unavailable` in HTTP errors and stream events. A more
specific code such as `context_length_exceeded` takes precedence over a broad
server error. An unnamed HTTP 500 still fails. A 503 is retryable by status
alone.

The [model loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam) retries
an unavailable provider with the same request if it has no output to keep.
Otherwise it saves the partial output and resumes from it.

## Retries after accepted timeouts

A timeout after the provider accepts a request allows one retry. The next
accepted timeout ends the call. When an intervening attempt breaks after
streaming output, the resumed call carries forward both the attempt number and
the accepted-timeout count. A successful response starts a fresh budget for the
next model step. See
[`retry_stream`](../apps/albedo/src/albedo/agent/model_loop/loop/retry.gleam)
and [`go_on`](../apps/albedo/src/albedo/agent/model_loop/loop.gleam).

## Transport

[`albedo_openai`](../packages/albedo_openai/src/albedo_openai.gleam) validates
client header values before transport. The pump in the
[`albedo_model_stream`](workspace-packages.md#current-packages) package,
[`albedo_model_stream/http`](../packages/albedo_model_stream/src/albedo_model_stream/http.gleam),
handles streaming exchanges over the `Transport` its caller passes, which holds
the connection options and a cap enforced on every budget.
[`network_context.transport`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam)
builds it in the sending process, applying the cap set by
`ALBEDO_PROVIDER_TIMEOUT_MS` when configured. Every provider wire passes
`network_context.transport()` where it calls `albedo_openai.exchange`,
`http.exchange`, or `http.with_body`. The
[`albedo_http`](../packages/albedo_http/src/albedo_http.gleam) workspace package
is the streaming client and exposes both ordinary receive and deadline-based
receive functions. The provider pump applies the idle timeout to every read
after the first-event deadline. See [workspace packages](workspace-packages.md)
for its interface.

A provider that writes one event per packet costs the daemon a socket read, a
scheduler wake, and a parse per event, which at 2000 tokens a second is most of
what streaming costs. While a stream is fast, its events coming under a
millisecond apart or several to a read, the pump reads with
`albedo_http.receive_gathered`: the socket goes passive for a millisecond and
one read takes everything that arrived. macOS stretches so short a timer to
about 3 ms (7 at most), which is what a fast stream's text waits; a quiet
stream's first bytes are still read the moment they come. Each event still
reaches the caller on its own and in order; the session merges a frame's deltas
when it publishes them.

The
[openai extension](../extensions/openai/src/albedo_ext_openai/extension.gleam)
identifies a turn or title request to an OpenAI-compatible endpoint with
`user-agent: albedo` (matching its `/models` request) and the session ID in
`session-id`. A gateway in front of several upstream accounts keeps a
conversation on one account and prompt cache using that header. If a session ID
is not plain header text (letters, digits, `-`, `.`, `_`), no `session-id`
header is sent. A profile may also configure extra `headers` in `config.json`
with `{session_id}` and `{session_name}` placeholders, shared by the
OpenAI-compatible and [Anthropic API](../extensions/anthropic_api/README.md)
extensions through
[`albedo_openai/headers`](../packages/albedo_openai/src/albedo_openai/headers.gleam).
The rules are under the
[OpenAI profile settings](../extensions/openai/README.md#profile-settings). The
Anthropic API extension sends them on `/messages`, `/messages/count_tokens`, and
Files API requests, beside `anthropic-version` and, on threaded Messages
requests, `anthropic-beta`. The request body gains no extra field because a
strict compatible server refuses unknown fields.

A caller opens a connection with `albedo_http.Options`, providing the route, the
trusted roots, and an optional admission check. The client reads no settings,
environment, or process state of its own. Provider requests and other Albedo
traffic take
[`network_context.connection_options`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam),
directly or inside its `transport`, combining the calling process's
[outbound route](network.md) with the roots kept by Albedo's
[trust policy](../apps/albedo/src/albedo/platform/network/trust.gleam) (lent by
the host through [host resources](runtime.md#host-resources)). Do not open
Albedo's outbound connections with `albedo_http.options()`, which connects
directly and trusts OTP's store unfiltered.

The
[connection coordinator](../packages/albedo_http/src/albedo_http/connect.gleam)
dials a hostname over IPv4 first and over IPv6 beside it once IPv4 has failed or
has taken 250 ms, the connection attempt delay of RFC 8305. When both were
dialed at once, a server answering on both families saw a second connection
beside most requests that closed before a byte was sent. HTTPS selects the first
connection that completes certificate verification, so a failed or stalled TLS
handshake on one family does not discard a usable connection on the other. IP
literals use only their own address family.

The client owns the request flow, pooled reuse, the replay rules, and each
connection's state.
[`framing`](../packages/albedo_http/src/albedo_http/framing.gleam) reads
response bodies, and the
[connection pool](../packages/albedo_http/src/albedo_http/pool.gleam) keeps
finished connections for the next request to the same host, route, and roots.

[`albedo_http/body`](../packages/albedo_http/src/albedo_http/body.gleam) owns a
body's plan, its length, whether it may be compressed, and its streaming write.
A body is iodata that may carry a deferred part, read only while it is written,
and one digest part, computed over the whole body. The writer reports a refused
send as `SendError` with the socket reason, and it reports a broken body rule as
a typed `Invalid`. The
[native adapter](../packages/albedo_http/src/albedo_http_ffi.erl) keeps only the
receive that waits on one socket and the walk over untyped body iodata.

Albedo builds its two kinds of part on that interface. A stored image's payload
is a deferred part of its known base64 size, which
[`types.base64_string` and `types.data_url`](../packages/albedo_model/src/albedo_model.gleam)
place inside the encoded JSON so a request holds at most one image payload at a
time. Claude's billing block carries a digest part through
[`attestation.spliced`](../packages/albedo_openai/src/albedo_openai/attestation.gleam),
whose `cch` digits are an XXH64 of the whole body. Encoded JSON passes a part
through untouched, and the coalescer in
[`albedo_openai_ffi`](../packages/albedo_openai/src/albedo_openai_ffi.erl) keeps
any tuple as it is.

The client builds TLS options and reads the trusted roots only for HTTPS
connections. Plain HTTP connections do not need that initialization.

One monotonic deadline covers fresh connection establishment, including DNS,
TCP, TLS, and socket handoff. Cleanup confirms that unselected attempts have
stopped before returning, and can finish after that deadline while workers are
being stopped. This deadline budget does not replace the separate send,
first-event, or response-body budgets.

Every provider connection is marked DSCP CS1 (bulk) after it connects, using
`tos` on IPv4 and `tclass` on IPv6. That marking helps routers that queue by
DSCP and Wi-Fi's background access category send games and calls ahead of large
request uploads. A platform that refuses the option leaves the connection
unmarked. See `mark_bulk` in
[`connect.gleam`](../packages/albedo_http/src/albedo_http/connect.gleam).

A wire requests a compressed request body with
[`body.zstd` or `body.gzip`](../packages/albedo_http/src/albedo_http/body.gleam).
The client compresses it once before taking a connection and adds the matching
`content-encoding`, so a pooled retry resends the same bytes. The streaming
client follows no redirects, so a compressed body only reaches the endpoint it
was chosen for. A body carrying a deferred part such as a stored image stays
uncompressed so payloads do not buffer together in memory. The client does not
check for a `content-encoding` the caller set, so each wire leaves such a body
plain itself.

Without an opt-in, only these routes use a coding:

| Route                                                                                                                                     | Coding | Evidence                                                                                                                                                                             |
| ----------------------------------------------------------------------------------------------------------------------------------------- | ------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Codex `https://chatgpt.com/backend-api/codex/responses` ([`wire.gleam`](../extensions/codex/src/albedo_ext_codex/wire.gleam))             | zstd   | The Codex CLI sends zstd to this backend ([`client.rs`](https://github.com/openai/codex/blob/main/codex-rs/core/src/client.rs), `responses_request_compression`, read 2026-12-20)    |
| OpenAI Responses at exactly `https://api.openai.com/v1` ([`extension.gleam`](../extensions/openai/src/albedo_ext_openai/extension.gleam)) | zstd   | OpenAI documents zstd for `POST /v1/responses` ([production best practices](https://developers.openai.com/api/docs/guides/production-best-practices), read 2026-12-20)               |
| Responses at exactly `https://api.fireworks.ai/inference/v1`                                                                              | gzip   | A live test refused zstd and decoded gzip. No public documentation states either                                                                                                     |
| Claude Messages `https://api.anthropic.com/v1/messages` ([`wire.gleam`](../extensions/claude/src/albedo_ext_claude/wire.gleam))           | gzip   | Claude Code gzips Claude API bodies to `api.anthropic.com` (`CLAUDE_CODE_GZIP_REQUEST_BODIES` in [environment variables](https://code.claude.com/docs/en/env-vars), read 2026-12-20) |

Every other route sends plain bodies, including OpenAI Chat Completions, every
token count, and custom bases. A server that compresses its answers or
advertises `Accept-Encoding` has not shown that it decodes request bodies, so
neither counts as evidence. A profile whose `headers` set `content-encoding`
sends the OpenAI and Fireworks routes a plain body under that header.

An OpenAI-compatible or Anthropic API profile can opt a base URL in with
`requestEncodings` (see the
[OpenAI-compatible provider's settings](../extensions/openai/README.md#profile-settings)).
Only model requests to that exact base are coded. A rotation to another key
account's endpoint and every token count send plain bodies. Albedo's proxy
accepts `gzip` and `zstd` request bodies at its front and on its relay routes
(see the [proxy README](../extensions/proxy/README.md)).

The coordinator owns the attempt processes, their cleanup, socket handoff, and
connection selection policy. Each attempt dials, upgrades to TLS, and checks an
IP literal's certificate through direct `gen_tcp`, `ssl`, and `public_key`
bindings in
[`connect.gleam`](../packages/albedo_http/src/albedo_http/connect.gleam).
Attempts must not send HTTP requests. Only the selected connection reaches the
request guard and HTTP writer. Preserve certificate and hostname verification,
pool ownership, and the rule that guarded requests never replay implicitly when
changing this path.

A provider's [outbound route](network.md) belongs to its extension ID. Tunnel
negotiation precedes destination TLS verification, and pool keys distinguish
routes and trusted roots. The SDK applies the resolved route to both streaming
and token-count callbacks.

## Request purpose

[`session_naming.gleam`](../apps/albedo/src/albedo/session/turns/session_naming.gleam)
sets [`Options.purpose`](../packages/albedo_model/src/albedo_model.gleam) to
`SessionTitle` so a provider adapter can distinguish title requests from turns
without using generic JSON overrides. Preserve
[provider and retry boundaries](contributing.md#preserve-provider-and-retry-boundaries)
when changing provider metadata.

## Mistral wire projection

[Mistral](../extensions/mistral/README.md) normalizes thinking chunks, projects
replay by reasoning effort, maps tool IDs over Chat Completions, and runs
browser PKCE sign-in ([sign-in ownership](auth.md#sign-in)).

## Claude image uploads

[Claude](../extensions/claude/README.md) caches Files API uploads in
`claude-files.json` with a daemon-wide 50 ms batch lock, generation-fenced 4xx
purging, and inline fallback.
[`sdk/anthropic_files`](../packages/albedo_sdk/src/albedo_sdk/anthropic_files.gleam)
owns the cache and the Files API calls; each provider names its own cache file.
The [Anthropic API](../extensions/anthropic_api/README.md) extension uses it
when a profile sets `uploadImages`.

A provider whose wire can name an uploaded file sets `Upstream.files`
([`sdk/extension`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)), and
only that wire may receive a picture whose data is `types.HeldData`: albedo
holds no bytes for it, so any other wire fails to send it. The
[proxy](../extensions/proxy/README.md#files) is the only producer and refuses
such a request for a route without `files`.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Models catalog](models.md)
- [Quota](quota.md)
