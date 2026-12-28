# albedo_openai

`albedo_openai` sends OpenAI-compatible Responses and Chat Completions requests
and converts their streams into shared model events. Its modules handle each
step:

- [`albedo_openai`](src/albedo_openai.gleam) exposes `Client`, `client`,
  `request`, `stream`, `stream_with`, and `stream_encoded`. The caller supplies
  transport and an event callback.
- [`albedo_openai/request`](src/albedo_openai/request.gleam) encodes requests.
- [`albedo_openai/stream`](src/albedo_openai/stream.gleam) selects the protocol
  reducer.
- [`albedo_openai/bridge`](src/albedo_openai/bridge.gleam) converts portable
  chat replay into Responses input and reduces Responses back to chat replay.
- [`albedo_openai/count`](src/albedo_openai/count.gleam) builds
  input-token-count bodies.
- [`albedo_openai/catalog`](src/albedo_openai/catalog.gleam) reads compatible
  model lists.
- [`albedo_openai/headers`](src/albedo_openai/headers.gleam) validates and
  expands a profile's custom HTTP headers with `{session_id}` and
  `{session_name}` placeholders, for every extension that sends them.

## Generate the wire codecs

Edit [openai.openapi.yaml](openai.openapi.yaml) and run
`packages/albedo_openai/generate.sh` from the repository root in `nix develop`.
Commit the [generated sources](src/albedo_openai/generated) with the schema. Add
`--check` to compare without writing.

The generator keeps field order for prompt caching. Records ending in `Fields`
expose ordered pairs so adapters can extend the request before serialization.
The reducers select the projection for each SSE event and keep the original
frame for replay and provider-specific metadata. The package uses only the
generated runtime's JSON property builders.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
