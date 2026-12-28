# Claude (`albedo_ext_claude`)

`"claude"` ([`extension.gleam`](src/albedo_ext_claude/extension.gleam), on by
default) connects Claude Pro and Max OAuth accounts and Console API keys to
Anthropic Messages, web search, and quota tracking. Custom Anthropic gateways
use [`anthropic-api`](../anthropic_api/README.md) instead.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `LoginPlugin`, `ModelsPlugin`, `ModelProviderPlugin`,
  `SearchPlugin`, `SettingsPlugin`, `QuotaPlugin`

The extension splits account management, request wiring, and search across three
modules:

- [`accounts.gleam`](src/albedo_ext_claude/accounts.gleam) owns OAuth exchange,
  credential selection, and quota recovery. A malformed profile stops
  authentication before OAuth selection. If no usable account refreshes,
  selection returns the last refresh error.
- [`wire.gleam`](src/albedo_ext_claude/wire.gleam) adds OAuth identity and beta
  headers (including `extended-cache-ttl-2025-04-11`, effort, and model-gated
  fast-mode betas) and calls `https://api.anthropic.com/v1/messages`.
- [`search.gleam`](src/albedo_ext_claude/search.gleam) backs Claude's
  `web-search` provider, requiring a server `web_search` tool call and
  deduplicating sources by URL with cited sources first.

## Message threads

Messages requests can opt into Anthropic's message-threads beta with either
subscription OAuth or an API key. A continuation sends only messages after the
last assistant turn and omits `system` and `tools`; Anthropic keeps them from
the create request. The caller still supplies the full history. If Anthropic
refuses the continuation with a thread error, the wire creates a new thread with
that history. If Anthropic refuses the create with a thread error, the wire
sends the full request once without a thread or its beta. Both retries happen
before delivering any events. The completed turn's `thread` is the Anthropic
message ID for the next continuation, and is empty when the reply came without a
thread. Token counts always send the full request without the beta.

## Files API image uploads

[`sdk/anthropic_files`](../../packages/albedo_sdk/src/albedo_sdk/anthropic_files.gleam)
uploads images with four linked workers and falls back inline on errors or cache
contention. Claude's cached file handles persist per account in
`claude-files.json` (content hashes mapped to `id`, `bytes`, and optional
`expires_at`). The Anthropic API extension shares the module with its own cache
file.

Short cache reads and merges take `albedo_file.with_lock`. Uploads use a single
daemon-wide batch slot with a 50 ms `Within` wait so contention never blocks
sends. A 4xx file error quarantines the caller process, bumps the account's
in-memory generation before purging, and discards in-flight uploads from older
generations.

A picture whose data is `HeldData` (a file the proxy's clients uploaded) goes as
its own file id and is never uploaded or counted. The upstream offers
`Upstream.files`, which uploads and deletes through the profile's current
credential, so the [proxy](../proxy/README.md#files) can pass its clients'
uploads straight to Anthropic.

See [authentication](../../robot-docs/auth.md) and
[provider requests](../../robot-docs/provider-requests.md).
