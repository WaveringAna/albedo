# Ask (`albedo_ext_ask`)

`"ask"` ([`extension.gleam`](src/albedo_ext_ask/extension.gleam)) scores lines
by how well they answer a question. `files.ask` and `transcript.ask` call it as
`ask.score` and keep the best lines
([`albedo_passages.py`](../../python/runtime/wire/albedo_passages.py)).

- **Requires**: `[]`
- **Uses**: `["history", "invalidate", "providers"]`
- **Tables**: `ask_sessions`, `ask_vectors`, `ask_places`, `ask_dropped`
- **Plugins**: `CommandPlugin`, `ClientPlugin` (`/attention`, `/embeddings`),
  `FollowPlugin`, `TransferPlugin`, and `StartupPlugin`, which starts the filler
  and returns the `ask.score` and `ask.near` routes, the service, and an
  observer of ended turns

The lines are scored by a saved profile whose provider has `attend`
([`sdk/retrieval`](../../packages/albedo_sdk/src/albedo_sdk/retrieval.gleam)),
such as [Stencil](../stencil/README.md).
[`attention.gleam`](src/albedo_ext_ask/attention.gleam) asks them in the order
chosen on `/attention`, the next one only when those above it fail. With none
on, `ask.score` answers null and both calls match by words. When all of them
fail it answers an error naming each, and the calls match by words and say so.

[`embeddings.gleam`](src/albedo_ext_ask/embeddings.gleam) holds the profile and
model chosen on `/embeddings`. There is one, with no fallback, because vectors
of two models do not compare. A choice embeds a word before it is saved.

Both live in the `ask` section of `extensions.json`: `order` and `off` as
[`sdk/provider_order`](../../packages/albedo_sdk/src/albedo_sdk/provider_order.gleam)
keeps them, and `embeddings` as `{"profile", "model"}`.

## Vectors

`transcript.ask` over a whole transcript sends the question to `ask.near`, which
answers the 100 passages nearest to it in meaning
([`near.gleam`](src/albedo_ext_ask/near.gleam)). `transcript.passages` ranks
them together with the passages that match by words
([`sdk/search`](../../packages/albedo_sdk/src/albedo_sdk/search.gleam)). The
question's own vector has half a second to arrive. When it does not, `ask.near`
answers an error, and the call goes by words and says so.

[`filler.gleam`](src/albedo_ext_ask/filler.gleam) makes the vectors, in one
process for the whole daemon and one request at a time. A session gets none
until its whole transcript is first asked about. It then goes from the newest
row back, a batch of about 128 passages for each request and transaction, and
takes up new rows as the session's turns end. A question uses what is there so
far. After a failed request the filler tries four more times, 30 seconds to 2
minutes apart, and then waits for the next question or turn. After a daemon
restart it waits for a session to be asked about again.

[`vectors.gleam`](src/albedo_ext_ask/vectors.gleam) keeps them. A vector is the
first 256 numbers, a byte each
([`vector.gleam`](src/albedo_ext_ask/vector.gleam)), stored once for each text,
profile and model, so a branch shares its source's. `ask_places` says which
passages of which session have it, and triggers delete a vector with its last
place. One passage takes about 350 bytes with its keys and indexes. A question
reads every vector of its session, a page at a time.

Deleting a session or choosing another model deletes only rows of
`ask_sessions`, which leaves the ID in `ask_dropped`. The filler then deletes
the places 128 at a time, because a long session's would hold the store's writer
for seconds. It does so when a turn ends anywhere. A rewind deletes its places
at once. Vectors do not move with a session to another daemon; it makes its own.
