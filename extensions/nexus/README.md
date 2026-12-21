# Nexus (`albedo_ext_nexus`)

`"nexus"` ([`extension.gleam`](src/albedo_ext_nexus/extension.gleam)) connects
API-key profiles to Fireworks router models. The endpoint's `/models` list is
the picker's catalog and the authority for router tiers.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"nexus"`)

The profile's `baseUrl` is the Fireworks OpenAI-compatible endpoint
(`https://api.fireworks.ai/inference/v1`). Responses requests are sent gzip
compressed, as Fireworks accepts gzip and rejects the zstd bodies OpenAI takes.

## Tiers

Fireworks serves one base model through several router paths, such as
`accounts/fireworks/routers/<name>-ultrafast`, `-spot`, `-flex` and `-us-spot`.
The extension reports those variants as the model's tiers
([`tiers.gleam`](src/albedo_ext_nexus/tiers.gleam)): a session's tier picks
which router path the request's model id becomes, and no tier sends the selected
model id as it is. `models/` ids win the `standard` tier over a router with the
same base.
