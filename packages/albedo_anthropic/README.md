# albedo_anthropic

`albedo_anthropic` encodes model requests and decodes streamed responses in the
Anthropic Messages format. Provider extensions supply authentication and
endpoint policy, while these modules handle encoding and streaming:

- [`albedo_anthropic/request`](src/albedo_anthropic/request.gleam) owns request
  encoding options and message conversion.
- [`albedo_anthropic/stream`](src/albedo_anthropic/stream.gleam) supplies the
  reducer for the shared model-stream transport.
- [`albedo_anthropic/thread`](src/albedo_anthropic/thread.gleam) selects a
  continuation's messages and replays the full request after a thread error:
  first as a create if it tried to continue, then without a thread if needed.

## Generate the wire codecs

Edit [anthropic.openapi.yaml](anthropic.openapi.yaml) and run
`packages/albedo_anthropic/generate.sh` from the repository root in
`nix develop`. Commit the [generated sources](src/albedo_anthropic/generated)
with the schema. Add `--check` to compare without writing.

The generator keeps field order for prompt caching. Records ending in `Fields`
expose ordered pairs so adapters can extend the request before serialization.
The reducers select the projection for each SSE event and keep the original
frame for replay and provider-specific metadata. The package uses only the
generated runtime's JSON property builders.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
