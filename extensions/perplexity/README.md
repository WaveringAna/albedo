# Perplexity (`albedo_ext_perplexity`)

`"perplexity"` ([`extension.gleam`](src/albedo_ext_perplexity/extension.gleam),
on by default) connects API-key profiles to Perplexity Agent API models and
Search API web search.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"perplexity"`),
  `SearchPlugin` (`"perplexity"`), `SettingsPlugin`

Model requests use the Responses wire through a profile-bound key pool, and
[`search.gleam`](src/albedo_ext_perplexity/search.gleam) implements web search
and search settings. Invalid profile settings stop model requests before the
extension can fall back to an environment or default endpoint.

See [authentication](../../robot-docs/auth.md) and
[web search](../web_search/README.md).
