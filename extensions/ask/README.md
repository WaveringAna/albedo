# Ask (`albedo_ext_ask`)

`"ask"` ([`extension.gleam`](src/albedo_ext_ask/extension.gleam)) scores lines
by how well they answer a question. `files.ask` and `transcript.ask` call it as
`ask.score` and keep the best lines
([`albedo_passages.py`](../../python/runtime/wire/albedo_passages.py)).

- **Requires**: `[]`
- **Uses**: `["invalidate", "providers"]`
- **Tables**: `[]`
- **Plugins**: `ToolPlugin` (the `ask.score` route), `CommandPlugin`,
  `ClientPlugin` (`/attention`, `/embeddings`), `ServicePlugin`

The lines are scored by a saved profile whose provider has `attend`
([`sdk/retrieval`](../../packages/albedo_sdk/src/albedo_sdk/retrieval.gleam)),
such as [Stencil](../stencil/README.md).
[`attention.gleam`](src/albedo_ext_ask/attention.gleam) asks them in the order
chosen on `/attention`, the next one only when those above it fail. With none
on, `ask.score` answers null and both calls match by words. When all of them
fail it answers an error naming each, and the calls match by words and say so.

[`embeddings.gleam`](src/albedo_ext_ask/embeddings.gleam) holds the profile and
model chosen on `/embeddings`. There is one, with no fallback, because vectors
of two models do not compare. A choice embeds a word before it is saved. Nothing
reads it yet.

Both live in the `ask` section of `extensions.json`: `order` and `off` as
[`sdk/provider_order`](../../packages/albedo_sdk/src/albedo_sdk/provider_order.gleam)
keeps them, and `embeddings` as `{"profile", "model"}`.
