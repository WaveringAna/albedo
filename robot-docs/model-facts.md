# Model facts

Albedo keeps facts about models that the catalogs lack in one table,
`model-facts.json`. Each entry matches requests by provider extension, endpoint
host, and model, and carries one or more sections:

- `cache` holds the prompt-cache lifetime and prices, read by
  [`cache_ttl`](../packages/albedo_sdk/src/albedo_sdk/cache_ttl.gleam). See
  [Prompt cache TTL table](cache-ttl.md).
- `context` holds a default context window, read by
  [`context_limits`](../packages/albedo_sdk/src/albedo_sdk/context_limits.gleam).
  See [context windows](#context-windows).
- `media` holds the copies a model receives of a long clip, the fastest frame
  rate it samples, what a clip costs, and how many pictures a request may carry,
  read by
  [`media_facts`](../packages/albedo_sdk/src/albedo_sdk/media_facts.gleam). See
  [copies a model takes in](media.md#copies-a-model-takes-in).
- `reasoning` holds supported reasoning effort levels and an optional provider
  default, read by
  [`reasoning_facts`](../packages/albedo_sdk/src/albedo_sdk/reasoning_facts.gleam).
  See [reasoning efforts](#reasoning-efforts).
- `modalities` holds the input modalities a model accepts, read by
  [`modality_facts`](../packages/albedo_sdk/src/albedo_sdk/modality_facts.gleam).
  See [input modalities](#input-modalities).

[`model_facts`](../packages/albedo_sdk/src/albedo_sdk/model_facts.gleam) owns
the layers, the merge, matching, and the remote copy. Each section's module owns
its decoder and what its values mean. The shipped data is
[`priv/model-facts.json`](../apps/albedo/priv/model-facts.json).

## Entries

An entry has an `id`, an optional `match`, an optional `note`, provenance, and
its sections. Provenance consists of `evidence` (`documented`, `measured`,
`implemented`, `folklore`, or `unknown`, which is the default), `source`, and
`checked`. Because the sections of one entry share that provenance, put facts
with different sources in separate entries.

`match` can restrict `extension`, `host`, and `model`, each as a pattern or a
list of patterns. A pattern matches case-insensitively, with `*` matching any
run of characters, and an absent field matches anything.
`model_facts.matches_glob` performs the matching.

A lookup takes the first entry in table order that matches and carries the
section it wants. An entry with only a `context` section never shadows a `cache`
entry below it. Within `media`, a section that holds only `maxImages` never
shadows the fidelity of an entry below it, and one without `maxImages` never
shadows a count below it. List specific entries before general ones. An entry
whose section fails to decode is reported on standard error and left out of that
section's lookups.

## Layers

`model_facts` reads these files and merges them by `id`, with later layers
winning:

1. `default` reads the shipped `priv/model-facts.json`.
2. `remote` reads `$ALBEDO_HOME/model-facts-remote.json`, fetched from a URL.
3. `cache-ttl` reads `$ALBEDO_HOME/cache-ttl.json`, the cache override from
   before this table.
4. `context-limits` reads `$ALBEDO_HOME/context-limits.json`, the context
   override from before this table.
5. `local` reads `$ALBEDO_HOME/model-facts.json`.

A later entry replaces an entry with the same ID whole, in place, so an override
repeats every section it keeps. New IDs go before every entry of earlier layers.
Entries merge before their sections decode, so an invalid override still shadows
the entry it replaces. Duplicate IDs invalidate a layer.

An entry with no section that has a top-level `policy` is read as a `cache`
section using the fields `cache-ttl.json` used, and one with a top-level
`contextTokens` is read as a `context` section. Existing `cache-ttl.json` and
`context-limits.json` files, and remote URLs that serve the old cache table,
keep working without edits. Write new entries in sections. A daemon from before
this table ignores `model-facts.json` and reads only the old files.

[`layered_table`](../packages/albedo_sdk/src/albedo_sdk/layered_table.gleam)
reads each layer. Files are limited to 1 MiB. Each section keeps its own parsed
layers and decoded table, cached by file size and modification time. A malformed
revision keeps the layer's last good entries and reports an error. Transient
read errors are retried. A missing layer other than `default` contributes no
entries and no error.

## Remote copy

The `modelFacts` section of extension settings names the remote source. `url`
defaults to `priv/model-facts.json` on the repository's main branch, and `null`
disables fetching. `refreshHours` defaults to 24, and zero disables background
refreshes. When `modelFacts` is absent or `null`, the `cacheTtl` section from
before this table is read in its place with the same fields, and a URL it names
that serves the old cache table still works.

Reading the cache section (`cache_ttl.table`) or a model's media facts
(`media_facts.lookup`) starts a background refresh of a stale copy. Context,
reasoning, and modality lookups do not, since every catalog answer makes one.
`model_facts.reload` (run by `/reload`) fetches the copy immediately and reports
any failure. A failed fetch keeps the previous copy. A fetched body is committed
only when it is valid JSON that passes the layer check, and a successful
replacement invalidates every section's caches even if the file revision appears
unchanged.
[`sdk/cached_fetch`](../packages/albedo_sdk/src/albedo_sdk/cached_fetch.gleam)
performs the fetch.

## Context windows

A `context` section has `tokens`, a window from 1 to 100,000,000:

```json
{ "id": "fixture-cap", "match": { "model": "fixture" }, "context": { "tokens": 100000 } }
```

[`extension.model_info`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
uses the first matching context entry as the model's default window. Albedo
matches the serving extension, endpoint host, and requested model ID first. If
none match, it tries the catalog's provider, endpoint, and model ID. A catalog
can supply the endpoint when the profile omits it. A matching entry supplies the
window without inventing an output limit or input modalities. Its source
includes `context-limits (<id>)`. When the catalog's window is larger, it
becomes `max_context_tokens`, so `/raise-cap` and the model picker can still
raise the cap to the provider's ceiling. The shipped table has no context
entries.

To declare a private model's window for every session on its endpoint, add an
entry to `$ALBEDO_HOME/model-facts.json` on the daemon host:

```json
{
  "version": 1,
  "entries": [
    {
      "id": "gateway-local-chat",
      "match": { "extension": "openai", "host": "gateway.example", "model": "local-chat" },
      "context": { "tokens": 262144 }
    }
  ]
}
```

Run `/compact-at` without an argument to inspect the effective window. In the
[TUI model picker](../cli/internal/tui/screens/pickers/model/picker.go), Ctrl+E
sets a compaction window across profiles using that model ID. It also works when
the model has no known window. An empty field clears the saved choice. A numeric
`/compact-at` overrides the window for just the current session, and the model
may set it too, mid-turn, with the same parsing and bounds.

## Reasoning efforts

A `reasoning` section has `efforts`, a list of effort names (`none`, `minimal`,
`low`, `medium`, `high`, `xhigh`, or `max`), and an optional `default` effort
that must appear in `efforts`:

```json
{
  "id": "gateway-local-reasoner",
  "match": { "extension": "openai", "host": "gateway.example", "model": "local-reasoner" },
  "reasoning": { "efforts": ["low", "high", "max"], "default": "high" }
}
```

[`reasoning_facts`](../packages/albedo_sdk/src/albedo_sdk/reasoning_facts.gleam)
normalizes `efforts` to unique levels ordered lowest first and rejects unknown
effort names or a `default` outside `efforts`. An empty `efforts` list is valid
and clears reasoning efforts even when a catalog or name heuristic reported
some.

[`extension.with_model_facts`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
applies the first matching `reasoning` entry, trying the serving extension,
endpoint host, and model ID before the catalog's identity. Both
`extension.model_info` and provider extensions calling
`extension.within_listed_efforts` call `with_model_facts`, so `GET /models`, the
model pickers, session effort validation, and outbound request encoding read the
same levels. A matching entry overrides the catalog's effort list without
inventing a context window or input modalities, and its source includes
`reasoning (<id>)`. When `default` is present, it becomes the provider default.
When `default` is omitted, an Albedo fallback default follows the new list and a
provider default stays only if the new list still offers it. The shipped table
has no reasoning entries.

## Input modalities

A `modalities` section has `input`, a nonempty list of input modality names such
as `text`, `image`, `audio`, or `video`:

```json
{
  "id": "gateway-local-vision",
  "match": { "extension": "openai", "host": "gateway.example", "model": "local-vision" },
  "modalities": { "input": ["text", "image"] }
}
```

[`modality_facts`](../packages/albedo_sdk/src/albedo_sdk/modality_facts.gleam)
trims, lowercases, and deduplicates `input`, and rejects empty lists or blank
names.
[`extension.with_model_facts`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
applies the first matching `modalities` entry with the same route-first
precedence as `context` and `reasoning`. A matching entry overrides the
catalog's `input_modalities` without inventing a context window or reasoning
efforts, and its source includes `modalities (<id>)`. The shipped table has no
modality entries.

An entry whose sections share the same provenance can combine `context`,
`reasoning`, and `modalities` in one object:

```json
{
  "version": 1,
  "entries": [
    {
      "id": "gateway-local-chat",
      "match": { "extension": "openai", "host": "gateway.example", "model": "local-chat" },
      "context": { "tokens": 262144 },
      "reasoning": { "efforts": ["low", "high", "max"], "default": "high" },
      "modalities": { "input": ["text", "image"] }
    }
  ]
}
```

## Related pages

- [All topics](README.md)
- [Prompt cache TTL table](cache-ttl.md)
- [Audio and video input](media.md)
- [Models](models.md)
- [Change guidance](contributing.md)
