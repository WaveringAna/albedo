# Web search (`albedo_ext_web_search`)

`"web-search"` ([`extension.gleam`](src/albedo_ext_web_search/extension.gleam),
on by default) provides the Python `web_search` function and delegates searches
to eligible provider extensions in configured user order.

- **Requires**: `[]`
- **Uses**: `capability.Invalidate`, `capability.Providers`
- **Tables**: `[]`
- **Plugins**: `ToolPlugin` (`web_search`), `CommandPlugin` (`/web-search`),
  `ClientPlugin` (`listWebSearchProviders`), `ServicePlugin`

## Search interface

`await web_search(query, limit=8)`
([`web_search.py`](../../python/bindings/services/albedo_plugins/web_search.py))
returns a record with `answer` and `sources` (`title`, `url`, `snippet`,
`published`) and records a `web` trace activity. The host rejects blank queries
and `limit` values outside `1..50`. Provider responses are untrusted external
content.

## Provider order

[`sdk/provider_order`](../../packages/albedo_sdk/src/albedo_sdk/provider_order.gleam)
reads `order` and `off` from the `web-search` settings section. Named providers
run first in order, omitted providers follow in registry order, and providers in
`off` are skipped. `search` falls back to the next provider when one errors or
returns an empty answer with no sources, otherwise failing with `unavailable`.

Eligible provider extensions are [Claude](../claude/README.md),
[Codex](../codex/README.md), [Exa](../exa/README.md),
[Perplexity](../perplexity/README.md), and [SearXNG](../searxng/README.md).
Claude's search adapter
([`search.gleam`](../claude/src/albedo_ext_claude/search.gleam)) requires a
server `web_search` tool call and deduplicates sources by URL with cited sources
first.

## Settings service

[`service.gleam`](src/albedo_ext_web_search/service.gleam) serves
`GET /extensions/web-search/providers` and
`POST /extensions/web-search/providers/{name}` (with `change` set to `up`,
`down`, or `toggle`). `/web-search` opens provider selection in the
[terminal client](../../robot-docs/tui.md), and the
[web client](../../robot-docs/web.md) exposes the corresponding settings panel.
