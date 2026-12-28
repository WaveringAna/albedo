# Nexus (`albedo_ext_nexus`)

The [Nexus extension](src/albedo_ext_nexus/extension.gleam) connects Albedo to
Fireworks. The default `baseUrl` is `https://api.fireworks.ai/inference/v1`.
Only that endpoint gets gzip-compressed Responses requests.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"nexus"`), `LoginPlugin`

## Key and sign-in

**Signing in replaces the Fireworks key stored by the nexus CLI.** The
[nexus CLI](https://github.com/fw-ai-external/nexus-cli) deletes the old key.
Browser keys last seven days. Sign in again as the same user to renew your key
without changing your place in the rotation. A different user joins the
rotation.

If you already have a CLI key, you can skip sign-in. Add a Nexus profile for the
Fireworks endpoint without a key or account. Custom endpoints never inherit the
CLI key. The resolver checks the profile endpoint once and uses it throughout
account selection. Invalid settings stop resolution before CLI lookup.

`/login` starts `nexus login --browser --json --no-open --paste-code --force` in
a [pseudo-terminal](../../python/runtime/services/albedo_nexus_login.py). Open
the link in any browser and paste the code back into Albedo. The
[sign-in flow](src/albedo_ext_nexus/login.gleam) saves the new key as an
account. If you have no Nexus profile, it creates one with the first model in
the picker and the Responses API. If the model list is unavailable, only the
account is saved. The next sign-in tries again.

Signing out removes Albedo's copy, not the CLI key. Signing out of the last
account also removes Nexus profiles without another account or their own key,
including profiles that relied on the CLI key.

### How Albedo follows key changes

[Albedo looks for the CLI](src/albedo_ext_nexus/cli.gleam) at `$NEXUS_CLI` if
set. Otherwise it checks `PATH`, then `~/.local/bin/nexus`. It reads the account
name and expiry from `~/.nexus/minted-key.json`. A
[saved CLI account](src/albedo_ext_nexus/accounts.gleam) uses the CLI's latest
key only if the usernames match.

Albedo checks the metadata before and after `nexus key export --stored-only`. If
it changes mid-export, Albedo retries once rather than pairing the key with the
wrong account. It caches exports for a minute by key ID. A new ID takes effect
immediately. Without an ID, Albedo exports the key on every read.

## Tiers

The picker and `agents.models()` show one entry per base model. Use `/tier` to
choose a route such as `ultrafast`, `spot` or `flex`. Clearing the tier sends
the selected model ID unchanged. You can still select any ID the endpoint lists
at `/models`, including a router ID saved in an earlier session.

[The extension](src/albedo_ext_nexus/tiers.gleam) groups router paths like
`accounts/fireworks/routers/<name>-ultrafast` with
`accounts/fireworks/models/<name>`. Only router names carry tier markers. A
`models/` name ending in `-fast` is a model in its own right. Models in
different accounts stay separate.

The picker prefers the profile's configured ID, then the standard tier, then the
first available tier. For the standard tier, a `models/` ID takes precedence
over a router.
