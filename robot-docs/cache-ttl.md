# Prompt cache TTL table

The TTL table supplies initial cache-warmth estimates. Provider request
measurements can replace those estimates. The table also supplies a clock and
price inputs to [cache warming](../extensions/warm/README.md). Its values are
priors, not guarantees about a provider's current behavior. The table forms the
`cache` section of [model facts](model-facts.md), which owns the layers, merge,
matching, and refresh.
[`cache_ttl`](../packages/albedo_sdk/src/albedo_sdk/cache_ttl.gleam) owns the
types and lookup.

## Format

A `cache` section has a `policy`, a `clock`, and optional tiers, read
multiplier, and survival estimate. A tier contains seconds and an optional write
multiplier. The entry's evidence and source metadata describe it. The accepted
shapes and values are defined by `entry_decoder` and its helper decoders in
[`cache_ttl.gleam`](../packages/albedo_sdk/src/albedo_sdk/cache_ttl.gleam). The
shipped entries are in
[`priv/model-facts.json`](../apps/albedo/priv/model-facts.json).

`Refresh` and `Fixed` entries with a tier provide a clock. `Evict` and `Unknown`
do not. `lifetime` uses the shortest explicit cache mark when present, otherwise
the first clock tier. `for_call` resolves the profile's extension and the
endpoint host before lookup. The first matching entry with a `cache` section
wins.

## HTTP API

`GET /models?view=cache-policy` returns paginated entries with a `cache`
section, every model-facts layer's report, a matching entry, and a continuation
when needed. Each entry is flat, placing its cache fields beside its provenance
as before model facts were introduced. The lookup uses `extension`, `host`, and
`model` parameters, defaulting absent values to empty strings. Provider
parameters are rejected for this view. See the route in
[`http_resources.gleam`](../apps/albedo/src/albedo/http/configuration/http_resources.gleam)
and its contract in [`openapi.yaml`](../docs/openapi.yaml).

## Related pages

- [All topics](README.md)
- [Model facts](model-facts.md)
- [Change guidance](contributing.md)
- [Cache warming](../extensions/warm/README.md)
- [Provider requests](provider-requests.md)
