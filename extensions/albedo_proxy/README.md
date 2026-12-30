# Albedo proxy client (`albedo_ext_albedo_proxy`)

`"albedo-proxy"`
([`extension.gleam`](src/albedo_ext_albedo_proxy/extension.gleam), on by
default, shown as Albedo) uses the models of another Albedo through its
[proxy](../proxy/README.md). A profile needs that proxy's address and key.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"albedo-proxy"`),
  `AgentProxyPlugin`

```json
{
  "extension": "albedo-proxy",
  "baseUrl": "http://mac:4318",
  "protocol": "responses",
  "model": "claude/claude-opus-5-5"
}
```

An address without a path gets `/v1`. Keys are saved as
[key accounts](../../robot-docs/auth.md#typed-key-accounts). The model list, and
each model's inputs and efforts, come from the proxy's `/models`
([`endpoint_models`](../../packages/albedo_models_dev/src/albedo_models_dev/endpoint_models.gleam)).

## Remote agents

Select `acp:<flavor>/<profile>/<model>` on your Albedo profile, for example
`acp:antigravity/agy/gemini-4-neon`. The
[proxy](../proxy/README.md#share-an-acp-agent) runs the agent. Your session,
tools and Python kernel stay here. Only use a proxy you trust to run tools here.

Switching agents waits for the turn to end. Changing models on one agent keeps
the conversation. Changing the agent, address or key starts another. Agent
requests never fall back to chat.

## Kept conversations

[`wire.gleam`](src/albedo_ext_albedo_proxy/wire.gleam) speaks the proxy's
Responses route. A turn is sent with `store: true`, and the next turn names it
as `previous_response_id` and sends only what is new, so a long session sends
kilobytes per turn. The model loop decides which turns may continue
([provider requests](../../robot-docs/provider-requests.md#kept-conversations)).
This is the only provider that asks a server to store a conversation. Titles,
summaries, side questions and other calls that are not the session's own turn
send `store: false` and their whole input.

The other Albedo keeps each stored response for 7 days after its last use, on
its own disk. Media dropped here with `/shake`, and messages removed by a rewind
or a deleted session, stay there until then.

A picture or clip travels once per chain. A fold starts a new chain, whose first
request carries again the media still in the kept tail. Bodies are sent as zstd,
except one that holds a stored picture, which goes plain
([transport](../../robot-docs/provider-requests.md#transport)).

A reply's reasoning item carries its response id. Sent back in a new chain, it
has the proxy replay the reply's own output, signed or encrypted reasoning
included, while the response is still kept.

## When a chain cannot continue

- `previous_response_not_found` sends the whole history once, in the same
  attempt and before any event is delivered.
- A 404 for the route means a proxy from before 14 December 2026. The request
  goes to `/chat/completions` instead, and so does every request to that address
  for an hour. The turn names no thread, and the daemon log says so.
- A whole history over the proxy's `--max-request-bytes` is folded once and sent
  again. If that does not fit either, the turn ends and names `/shake`.

A proxy from 14 to 20 December 2026 serves Responses but does not decode zstd,
and refuses these requests. Update it.
