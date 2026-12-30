# Proxy (`albedo_ext_proxy`)

`"proxy"` ([`extension.gleam`](src/albedo_ext_proxy/extension.gleam), off by
default) exposes OpenAI Chat Completions, Anthropic Messages, with Anthropic's
Files API, and Open Responses over saved provider profiles. It can also share
[selected ACP agents](#share-an-acp-agent). See
[authentication](../../robot-docs/auth.md) and
[models](../../robot-docs/models.md).

- **Requires**: `[]`
- **Uses**: `capability.Models`, `capability.Upstream`, `capability.LocalAgents`
- **Tables**: `proxy_turns`, `proxy_files`, `proxy_responses`
- **Plugins**: `ServicePlugin`, `SettingsPlugin`, `TransferPlugin`

## Share an ACP agent

On the computer with the agent, set up a local [ACP profile](../acp/README.md)
and sign in there. To share a profile named `agy`, merge this into
`$ALBEDO_HOME/extensions.json`:

```json
{
  "enabled": { "proxy": true },
  "proxy": { "acpProfiles": "agy" }
}
```

`acpProfiles` lists local profile names separated by commas. The proxy shares
none by default. It cannot reshare another computer's agents.

**Anyone with the proxy key can start these agents and use their accounts and
native tools.** Rotate the key before sharing if you no longer trust everyone
who has it. A new key blocks new connections with the old key. Removing a
profile blocks the next prompt even on an open connection. Stop the proxy to
disconnect everyone immediately.

Run `albedo proxy` for loopback or `albedo proxy --allow 100.64.0.0/10` for a
tailnet. Use a private connection or TLS. Any reverse proxy must forward
WebSocket upgrades.

On the other computer, choose **Albedo** in `/login`, enter the proxy address
and key, then select a model such as `acp:antigravity/agy/gemini-4-neon`. You
don't need to pair the computers or install the agent here. Only use a trusted
host: it sees your instructions, conversation and tool results and can run
Python in your session during a turn.

The [Albedo provider](../albedo_proxy/README.md#remote-agents) reads shared
models from `acp` in `GET /v1/models`. Until an agent reports its models, the
proxy lists the profile's saved model and `agent.models`. The
[ACP socket](../../robot-docs/acp-client.md#shared-agents) at `GET /v1/acp`
requires the proxy key, or the daemon token on the daemon itself, even with
`ALBEDO_PROXY_ALLOW_ANONYMOUS=1`.

## Endpoint

Routes under `/extensions/proxy`:

- `GET /v1/models`
- `GET /v1/models/{id}`
- `POST /v1/chat/completions`
- `POST /v1/messages`
- `POST /v1/responses`
- `POST /v1/files`, `GET /v1/files`
- `GET /v1/files/{id}`, `DELETE /v1/files/{id}`

Default admission requires the daemon token. Setting
`ALBEDO_PROXY_ALLOW_ANONYMOUS=1` switches these routes to `LocalAccess`. The
POST routes admit a body of any size, the others 65,536 bytes. Messages and
Files routes take the `beta=true` query Anthropic's SDKs add, and
`GET /v1/files` takes `limit` (1 to 1000, default 20). Uploads ignore `limit`
for compatibility. Generated parameter decoders check the query values and the
upload profile header before the proxy contacts a provider.

An oversized body on these relay routes is read and discarded, up to four times
the limit within 30 seconds, before the daemon answers 413 and closes the
connection, so a client that writes its whole body before reading sees the 413
instead of a reset. `albedo proxy`'s front
([`proxyserver`](../../cli/internal/webui/proxyserver/server.go)) forwards a
body of any size unless `--max-request-bytes N` sets a limit (`--save` keeps it
for the login service). With a limit it refuses a larger body with the same 413
and drain (at most 128 MB), whether its request log is on or off. It accepts the
proxy key as `Authorization: Bearer` or as `x-api-key`. Its own errors, and the
daemon's relay errors, carry `type: "error"` and an `error` object that both
OpenAI and Anthropic clients read.

A request body may arrive as `Content-Encoding: gzip` (or `x-gzip`) or `zstd`,
one coding in one field; `identity` reads as plain. The front checks the key,
decodes the body and forwards it plain, so the daemon never decodes it again. It
takes gzip of one or more members and zstd frames with or without a declared
size, with a window of at most 8 MiB. A coded or decoded body is held to
`--max-request-bytes` when set, else 100,200,000 bytes (the daemon's input
limit). Plain bodies are held to `--max-request-bytes` when set, and have no
limit otherwise. A body past the limit gets the same 413 and drain. One that is
truncated, followed by other bytes, or not in its coding gets 400, and any other
coding (`br`, `deflate`, stacked codings, two fields) gets 415 with
`Accept-Encoding: gzip, zstd`. A client calling the daemon's relay routes
directly gets the same codings after the daemon token is checked, held to
100,200,000 bytes coded and decoded whatever the front's limit. There zstd must
be one frame that declares its decoded size, as for every daemon route. A
streamed zstd body gets 400. Brotli is not decoded, since neither the Go modules
nor OTP carry a decoder.

Service routes receive the whole body in memory, so an uncapped request of
pictures costs the daemon its size. A client that uploads its pictures once (see
[Files](#files)), or names its previous response (see [Responses](#responses)),
sends kilobytes per turn instead.

`GET /v1/models` returns `<profile>/<model>` entries (the saved model for custom
endpoints, or the provider catalogue when available) with nonstandard `errors`
and `efforts` fields. Listing reads `Daemon.efforts` and `every_settings` once
to avoid per-entry quadratic settings reads. An entry whose model the cached
catalogs (`Daemon.model_info`) list input modalities for also carries
`architecture.input_modalities` and `architecture.output_modalities: ["text"]`,
the shape the generic OpenAI-compatible extension reads. The inputs are the
catalog's, kept only where a client can send them through the proxy to the
route's upstream (`Daemon.upstream`, resolved per entry): `image` unless the
upstream takes no images, `audio` when its clip types include WAV or MP3
(`types.chat_audio`), and no video or files, which the proxy has no part for.
Such an entry also carries a nonstandard `routes` object with the inputs each
route carries (`chat/completions`, `messages`, `responses`): Messages has no
part for audio. Without catalog modalities, or when the upstream does not
resolve, the entry has neither, and clients fall back to their own lookup.
`GET /v1/models/{id}` resolves `<profile>/<model>` (with a literal slash or
`%2F`) or a bare profile name (its saved model), returning 404 only for unknown
profiles.

## Translation

[`chat.gleam`](src/albedo_ext_proxy/chat.gleam) splits `model` at the first
slash, defaulting to the profile's saved model. All three routes decode requests
with the generated `albedo_wire/proxy` codecs
([wire generator](../../packages/albedo_wire/generate.sh)). The proxy also
checks role restrictions, nonblank identifiers and integer token limits. Invalid
requests return 400 in the route's error format.

The Messages schema closes each role's content blocks and tool definitions.
Responses accepts replayed items with provider fields, including messages
without a `type`. The adapters translate typed blocks, tools and options into
the shared conversation. Each route logs the names of unknown top-level fields
at debug level, excluding recognized client hints.

`reasoning_effort` or `reasoning.effort` must be a valid
[`Effort`](../../packages/albedo_model/src/albedo_model.gleam) supported by the
profile's model catalogue (or Bedrock Converse table). Otherwise,
`chat.check_effort` returns 400 naming accepted efforts before calling upstream.
`none` works only when listed in the model's catalogue. Non-streaming upstream
errors return 502, and SSE streams end with `[DONE]`. A streaming client that
disconnects ends its upstream request even while the provider is idle.

## Messages

[`messages.gleam`](src/albedo_ext_proxy/messages.gleam) reads an Anthropic
Messages request into the same conversation Chat Completions builds
(`chat.Completion`), so every route serves both wires and carried turns replay
the same way: the first `tool_use` id the client sees carries the saved turn's
token. `system` (a string or text blocks) becomes the instructions,
`output_config.effort` the effort, `stop_sequences`, `tool_choice` (with
`disable_parallel_tool_use`), `temperature` and `top_p` the options, and custom
tools their tools. User content takes text, images (base64 or a `file` source),
and `tool_result` blocks of text and images; a `tool_result` with `is_error` is
prefixed `[tool error]`. Assistant content takes text, thinking (its signature
is not checked; a carried turn replays its own) and `tool_use`. Documents, image
URLs and server tools are refused with 400. Unknown top-level fields are logged
at debug level and ignored.

A reply is a `message` object, or a server-sent event stream: `message_start`,
then `content_block_start`, `content_block_delta` (`text_delta`,
`thinking_delta`, `input_json_delta`) and `content_block_stop` per block, then
`message_delta` with the stop reason and usage, and `message_stop`. Thinking
blocks carry an empty signature. `message_start` waits for the provider to
answer and carries the usage it has metered by then: a Claude route counts the
input first, and one that counts only at the end starts with 0. A text or
thinking block stops when another block starts; a `tool_use` block stays open
until the turn settles, so the rest of its arguments can still follow, and a
call the provider never announced goes whole at the end. A failed upstream ends
the stream with an `error` event. `input_tokens` excludes cache reads and
writes, as Anthropic counts it. Errors use Anthropic's shape, typed by status
(`invalid_request_error`, `not_found_error`, `request_too_large`, `api_error`).

## Responses

[`responses.gleam`](src/albedo_ext_proxy/responses.gleam) serves
`POST /v1/responses` as the
[Open Responses](https://www.openresponses.org/specification) specification
describes it, over the same conversation the other routes build
(`chat.Completion`), so every profile serves it. `input` is a string or a list
of `message` (user, assistant, system or developer; text, `input_image` as a
base64 data URL, `input_audio` as a WAV or MP3 base64 data URL in `audio_url`,
`output_text` and `refusal` parts), `function_call`, `function_call_output` and
`reasoning` items. Function tools, `tool_choice` (`auto`, `none`, `required` or
a named function), `reasoning.effort`, `text.format`, `temperature`, `top_p`,
`max_output_tokens` and `parallel_tool_calls` map to the request; hosted tools,
file ids, `allowed_tools` and `background: true` are refused with 400. Other
known fields are accepted and ignored, unknown ones logged at debug level.

With `store` (the default), the proxy keeps the response in `proxy_responses`
([`chains.gleam`](src/albedo_ext_proxy/chains.gleam)) before the client hears it
ended: what the request added, its reply's native output tagged with the profile
that produced it, and the id of the response before it. A response the store
refuses is not reported as finished, since the client would drop history it
still needs: the whole reply becomes a 500 `server_error`, and a stream ends
with an `error` event and `response.failed` instead of `response.completed`. A
request that names `previous_response_id` reads the chain back by those links,
oldest first, and sends it upstream ahead of its own input, so the client sends
only what is new. `instructions` are not carried, as the specification says:
each request sends its own. The leading system and developer messages of a
chain's first input are kept with it and read as instructions on every later
turn, so the prompt a provider caches stays the same. An id no kept response
answers (never stored, unused for 7 days, or its chain broken by an expired
earlier response) is refused with 400, `code: "previous_response_not_found"` and
`param: "previous_response_id"`; the client then sends the whole conversation
without it. A response lasts 7 days from its last use, and continuing a chain
uses every response in it (refreshed at most once a day); saving a response
deletes the expired ones. Response chains stay on the daemon that served the
request when a session moves. The
[transfer adapter](src/albedo_ext_proxy/transfer.gleam) records this alongside
saved turns and files.

A stored reply says which response it is in the `encrypted_content` of its first
reasoning item, which is empty when the provider showed none before its answer.
A client that starts a new chain from its own history, as after removing old
turns, sends those items back, and the proxy replays that response's native
output to the profile that produced it, with the signed or encrypted reasoning
no portable form holds. The new chain keeps the id, not a copy, so replaying it
also counts as use. When the response is no longer kept, the reply is replayed
as the client wrote it, and the proxy logs it. A reply sent with `store: false`
carries no id.

The proxy still sends the upstream the whole conversation every turn, from its
own copy, so only the peer's hop stops growing. Where the provider keeps
conversations, it sends less: the request asks for a thread
(`types.StartThread`), the response keeps the provider's id for its reply when
the provider kept a thread (`Turn.thread`; a wire that fell back to a plain
request kept none), and the next request of the chain continues it
(`types.ContinueThread`) when it goes to the same profile with the same model,
instructions, tools, tool choice, effort and format, and adds no assistant turn
of its own. Anthropic's message threads are the one such wire (the
[Claude](../claude/README.md) and [Anthropic API](../anthropic_api/README.md)
extensions); every other wire ignores the option and sends everything. OpenAI's
Responses wires send `store: false` and never `previous_response_id`, so they
keep nothing. The [Albedo provider](../albedo_proxy/README.md) does, so one
proxy in front of another also sends it only what is new. The proxy's copy stays
the source of truth: a thread the provider dropped is started again from it.

A reply is a `response` object, or a stream of semantic events, each named for
its `type` and numbered by `sequence_number` from 0: `response.created` and
`response.in_progress`, then per output item `response.output_item.added`,
`response.content_part.added`, `response.output_text.delta` (or
`response.reasoning.delta` for thinking,
`response.function_call_arguments.delta` for a call), their `done` events and
`response.output_item.done`, and finally `response.completed` (or
`response.incomplete` when the reply stopped before it finished) carrying the
whole response. A failed upstream ends the stream with an `error` event and
`response.failed`. Errors use the specification's error object
(`invalid_request`, `not_found`, `server_error`).

The proxy serves no `GET` or `DELETE` of a response, `conversation` objects,
`/v1/responses/compact`, or the WebSocket transport.

## Files

[`files.gleam`](src/albedo_ext_proxy/files.gleam) serves Anthropic's Files API
without keeping the bytes. `POST /v1/files` reads the multipart `file` part and
passes it to the file store of a profile's upstream (`Upstream.files`, which
only the [Claude](../claude/README.md) extension offers), then records the id
the provider answers in `proxy_files`: the profile, filename, MIME type, size,
picture dimensions read from the header (0 for anything else), creation time and
last use. The profile is the one named in the `x-albedo-profile` header, else
the only saved profile whose upstream keeps files; with none or several, the
upload is refused with 400. `GET` lists or describes recorded files in
Anthropic's metadata shape, and `DELETE` deletes the file upstream before
forgetting it.

A Messages request may name a file only if this proxy issued it through the
profile the request goes to. Any other id, including one the provider holds but
the proxy never issued, is refused with 400 before the upstream is called. Every
peer of a daemon shares one proxy key, so the proxy, not a client, owns the
files: any key holder may name or delete any file the proxy issued. A named file
becomes a held picture (`types.HeldData`), which the Claude wire sends as
`{"type": "file", "file_id": …}`. Only pictures are carried; a file that is not
a PNG, JPEG or WebP is refused as an image.

A route whose upstream keeps no files cannot carry a held picture, so the
request is refused with 400 asking for the picture inline. The proxy does not
fetch the file to inline it: Anthropic serves back only files its tools created,
not uploads, and keeping a copy would defeat the point of uploading. Files
belong to the Anthropic account that uploaded them; a profile that rotates
between accounts may be refused a file another account holds, which Anthropic
answers and the proxy relays as 502.

A file nobody named for 30 days (`files.kept_seconds`, the same window as saved
turns) is deleted upstream and then forgotten by a background sweep that runs
after each upload, at most 50 files at a time. Naming a file in a request counts
as use, refreshed at most once a day. A file whose deletion fails stays for the
next sweep. A client that still names a swept file gets a 400 naming its
`file_id`; that request fails, and Albedo's Anthropic clients purge their file
cache on it and send the picture inline from the next one.

## Thinking

For thinking models, reasoning tokens count toward `max_tokens` or
`max_completion_tokens` and `completion_tokens`. Running out of budget while
thinking ends with `finish_reason: "length"` and little or no text.
`completion_tokens_details.reasoning_tokens` is omitted when the upstream
provider does not report a count (including Claude). Claude models think by
default when no effort is given. Because Claude's catalogue has no `none`
option, pick a lower supported effort such as `low` to reduce thinking budget
usage.

## Blocked replies

When the provider's filter blocks a reply, the turn ends in
[`types.ContentFiltered`](../../packages/albedo_model/src/albedo_model.gleam)
with the provider's category and explanation, either of which can be absent.
Each route sends the block in its own wire's terms, streamed and whole:

| Route            | Stop                                                               | Explanation                                             | Category                                     |
| ---------------- | ------------------------------------------------------------------ | ------------------------------------------------------- | -------------------------------------------- |
| Chat Completions | `finish_reason: "content_filter"`                                  | `refusal` of the message, or of a delta before the stop | in front of the explanation, as `cyber: ...` |
| Messages         | `stop_reason: "refusal"`                                           | `stop_details.explanation`                              | `stop_details.category`                      |
| Responses        | status `incomplete`, `incomplete_details.reason: "content_filter"` | a `refusal` part, last in the reply's message           | in front of the explanation, as `cyber: ...` |

The OpenAI wires define `refusal` as the model's own text and have no field for
a filter's explanation, so `refusal` is the closest place a client reads.
Albedo's decoders read it beside a content filter as the explanation and do not
replay it as something the model said. `stop_details` is null for every other
stop reason.

Text sent before the block has already reached the client and is incomplete. A
filter can also block a reply after a whole tool call, so the turn then carries
no calls and a client must not run one it saw stream.

A stop Albedo has no name for (`types.OtherFinish`, such as Anthropic's
`pause_turn`) goes out from Responses as `incomplete` with the provider's name
as its reason. Chat Completions sends `stop` and Messages sends `end_turn`,
which read as a finished reply.

## Streaming

Text and thinking stream as `delta.content` and `delta.reasoning_content`. Tool
calls stream as the Chat Completions spec describes: each call's first chunk
carries its `index`, `id`, `type` and `function.name`, and later chunks carry
the same `index` and fragments of `function.arguments`. Indices count from 0 in
the order calls first appear.

A call streams once its provider announces it with
[`CallStarted`](../../packages/albedo_model/src/albedo_model.gleam), the id and
name the turn's `tool_calls` will give it, before its argument fragments. The
closing chunk adds what the settled turn has beyond the streamed fragments
(Claude settles an empty input as `{}`), and sends whole every call that was
never announced. A provider that rewrote arguments it already streamed cannot
take them back; the proxy logs it.

## State

Providers need a tool-calling turn's own output back on the next request: signed
thinking, encrypted reasoning, item ids. Clients echo only the call ids, so the
proxy saves that output in `proxy_turns`
([`turns.gleam`](src/albedo_ext_proxy/turns.gleam)) under a random token, and
the first call the client sees gets the id `<provider id>__albedo__<token>`. A
streamed reply mints the token before its first call goes out and saves the row
when the turn ends, before the closing chunks; a nonstreaming reply saves it
before answering. A request that echoes the id replays the saved output verbatim
to the profile that produced it, and other profiles get portable history.

A row lasts 30 days from its last use, and replaying it counts as use (refreshed
at most once a day). Saving a turn deletes the expired rows through the
`last_used` index. There is no size bound beyond that: the table grows with
model output over the window, compressed with zlib.

A token no row answers, a store that cannot be read, or state that does not read
back replays the turn portably, and the proxy logs the reason (`chat.Lost`). Ids
from before the store carried the state itself as URL-safe base64 zlib; the
proxy still reads those (decompression capped at 4 MiB) and no longer writes
them.

Synthetic conversation IDs (`proxy-` plus 12 SHA-256 hex bytes) can also key
provider metadata. The seed includes the first user message and hashes of its
inline media. Normal session deletion does not remove rows a provider keeps
under such an ID from the daemon database.
