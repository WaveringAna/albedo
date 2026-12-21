# Nexus (`albedo_ext_nexus`)

`"nexus"` ([`extension.gleam`](src/albedo_ext_nexus/extension.gleam)) connects
API-key profiles to Fireworks router models. The endpoint's `/models` list is
the picker's catalog and the authority for router tiers.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"nexus"`), `LoginPlugin`

The profile's `baseUrl` is the Fireworks OpenAI-compatible endpoint
(`https://api.fireworks.ai/inference/v1`), which a profile with no `baseUrl`
also uses. Responses requests are sent gzip
compressed, as Fireworks accepts gzip and rejects the zstd bodies OpenAI takes.

## Key and sign-in

The Fireworks [nexus CLI](https://github.com/fw-ai-external/nexus-cli) keeps one
Fireworks key for the machine and prints it through
`nexus key export --stored-only`. When the CLI is installed (`$NEXUS_CLI`,
`nexus` on `PATH`, or `~/.local/bin/nexus`) and has a key, a nexus profile on
the Fireworks endpoint with no key or binding of its own uses that key
([`cli.gleam`](src/albedo_ext_nexus/cli.gleam)); the export is cached for a
minute and keyed by the CLI's minted key id, so a key the CLI rotates is picked
up at once; a key without an id is read fresh every time. The export reads
`~/.nexus/minted-key.json` before and after the key and keeps the key only when
both reads agree, so a key is never paired with the identity of a key the CLI
rotated to meanwhile. A profile bound to an account that came from the CLI
follows the CLI's current key only while the CLI is signed in as that
account's user, and so does a saved CLI key that a profile without a key or
binding finds. The account is named from `minted-key.json` (`displayName`,
`userName`), and its `expires_at` comes from the same file, so clients show when
the key runs out and list an expired one as needing a sign-in.

Signing in through `/login` runs the CLI's own flow
([`login.gleam`](src/albedo_ext_nexus/login.gleam)): the daemon starts
`nexus login --browser --json --no-open --paste-code --force` on a
pseudo-terminal
([`albedo_nexus_login.py`](../../python/runtime/services/albedo_nexus_login.py)),
shows the authorization URL the CLI prints — openable in a browser on any
machine, tailnet or phone included — and hands the code the page shows back to
the CLI. `--force` makes every sign-in a refresh: the CLI stores a new key and
deletes the old one, and the sign-in stores the new key as a nexus key account.
The CLI's browser-generated keys expire after seven days, so signing in again
from albedo renews the machine's key.

When no profile uses nexus, the sign-in creates one on the first model the
new key's endpoint lists, over the Responses API, with no `baseUrl`. When the
list cannot be read, the account is saved alone and the next sign-in creates
the profile. A profile added by hand for the Fireworks endpoint uses the CLI's
key without signing in again. A profile on any other endpoint never takes the
CLI's key.

The signed-in account is a saved account: it can be renamed, and signing it out
removes only albedo's copy. As with any model sign-in, the last sign-out also
removes the nexus profiles that name no other account and hold no key of their
own, even one that was running on the CLI's key. The CLI keeps its key, so a
Fireworks profile added afterwards uses it again.

## Tiers

Fireworks serves one base model through several router paths, such as
`accounts/fireworks/routers/<name>-ultrafast`, `-spot`, `-flex` and `-us-spot`.
The extension reports those variants as the model's tiers
([`tiers.gleam`](src/albedo_ext_nexus/tiers.gleam)): a session's tier picks
which router path the request's model id becomes, and no tier sends the selected
model id as it is. `models/` ids win the `standard` tier over a router with the
same base.
