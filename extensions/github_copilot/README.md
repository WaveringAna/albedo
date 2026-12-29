# GitHub Copilot (`albedo_ext_github_copilot`)

`"github-copilot"`
([`extension.gleam`](src/albedo_ext_github_copilot/extension.gleam), on by
default) connects GitHub device OAuth, pasted GitHub tokens, or `GITHUB_TOKEN`
credentials to the Copilot model API.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `LoginPlugin`, `ModelsPlugin`, `ModelProviderPlugin`
  (`"github-copilot"`), `QuotaPlugin`

[`accounts.gleam`](src/albedo_ext_github_copilot/accounts.gleam) exchanges
GitHub credentials for short-lived Copilot tokens and selects profile accounts.
It also supplies accounts for
[quota polling](../../robot-docs/quota.md#accounts).
[`catalog.gleam`](src/albedo_ext_github_copilot/catalog.gleam) combines
`models.dev` facts with the account's `/models` endpoint (preferring `/models`
where present). [`wire.gleam`](src/albedo_ext_github_copilot/wire.gleam) picks
each model's wire protocol and headers.

See [authentication](../../robot-docs/auth.md).
