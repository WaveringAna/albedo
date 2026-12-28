# Model authentication

Provider profiles select an upstream and its credentials. Account identity and
profile selection are separate. A profile can refer to a saved account, while
environment accounts come from the process environment. See [models](models.md)
and [quota](quota.md) for consumers of those choices.

## Credentials

[`credential_store`](../packages/albedo_sdk/src/albedo_sdk/credential_store.gleam)
owns `creds.json` under the Albedo home. Its `accounts` section holds provider
and service accounts (including Honcho OAuth service credentials under
`accounts.honcho`), `providers` holds profile API keys, `mcp` holds MCP
credentials, `mcp_editor` holds the sign-ins of the HTTP MCP servers ACP editors
supply, keyed by the digest of the workspace and the canonical server URL,
`discord` holds Discord bot tokens keyed by bot ID, and `webhooks` holds webhook
HMAC secrets keyed by hook ID. The file can contain secrets, though account
records also contain metadata. Its default write uses a temporary file with mode
`0600`, syncs it, and renames it into place. Mutations use the settings lock.

Discord bot tokens and webhook HMAC secrets live in `creds.json`, and their
SQLite columns select them by reference. See
[staged extension secrets](#staged-extension-secrets).

Honcho reads `accounts.honcho` as its canonical location, falling back read-only
to the top-level `honcho` service section for static `apiKey` setups and
promoting legacy OAuth grants under the settings lock before refreshing them.

`migrate` copies legacy account, MCP, and profile-key data into `creds.json`
before retiring the old files to backups. An unreadable credential store causes
migration to fail rather than overwrite it. Under the same lock, `migrate` then
runs the step its caller passes.
[`credentials.migrate`](../packages/albedo_sdk/src/albedo_sdk/credentials.gleam)
passes
[`account_migration.run`](../packages/albedo_sdk/src/albedo_sdk/account_migration.gleam),
which turns saved profiles and keys into accounts once per home. The module
merges saved profile keys into configuration on read, and a nonempty key still
in `config.json` takes precedence.

### Staged extension secrets

Discord bot tokens and webhook HMAC secrets use staged references from
[`credentials`](../packages/albedo_sdk/src/albedo_sdk/credentials.gleam). The
SQLite secret column (`discord_bots.token` or `webhook_hooks.secret`) holds a
reference, `albedo-creds:` followed by a random name. A marker column
(`discord_bots.token_ref` or `webhook_hooks.secret_ref`) holds a copy of that
reference. `creds.json` holds the secrets under `<section>.<row id>.<name>` as
`{"secret"}`. `credentials.SecretColumn` carries both columns. The secret column
holds a reference only when the marker equals it. A legacy secret from before
`creds.json` held them has no marker, even one that happens to start with
`albedo-creds:`. A build from before the marker that rotates a row writes its
new secret into the column and leaves the marker stale. In both cases the column
is used as written.

Every write that changes a secret goes through `credentials.replace`. It runs in
a process of its own, which holds the settings lock from start to finish and
which the caller only waits for:

1. It saves the new secret under a fresh name.
2. It runs the caller's `commit` with the reference. That SQLite write stores
   the reference in both columns and is what selects the new secret.
3. On success it keeps only the secret the reference names. On failure it drops
   the new secret, and the row keeps the one it had.

A caller that stops, as a cancelled request does, leaves the operation running:
the write `commit` queued still runs, and the lock stays held until the writer
answers, so no sweep drops the secret that write selects. A caller that already
holds the settings lock runs the operation itself, because a separate process
would wait for the caller's lock. `commit` waits for the writer while holding
the settings lock, the order core configuration uses, so no writer callback may
take that lock.

A delete runs its revision-checked SQLite delete first, which answers the
columns the row held, and then calls `credentials.forget` with them. `forget`
drops only the secret those columns selected. A row saved under the same id
after the delete, as a re-import is, keeps its own secret even when the cleanup
runs late. Any other secret the deleted row left stays for the sweep.

`credentials.resolve` reads the secret a row selects. It reads `creds.json`
(`credentials.staged`) only for a row that holds a reference, so an unreadable
`creds.json` stops only those rows: legacy secrets still resolve, and deletes do
not read it. Discord resolves each bot's token separately, so an unreadable
`creds.json` stops only the bots whose tokens it holds, and a bot already
running keeps its token. A reference with no staged secret resolves to `""`,
which never verifies or logs in. A failed `creds.json` save, a failed or
stale-revision commit, or a crash between the two writes leaves the row with its
old secret.

A reader that reads a row and `creds.json` separately can see a rotation between
the two reads: the row names the new secret before the file holds it, or the old
one after its cleanup. `credentials.misses` reports a reference that a
successfully read file lacks. `credentials.consistently` reads the file and then
runs the reader's own row reads, and while the reader answers `Reread`, it reads
both again, up to `credentials.rereads` times, before it takes the `otherwise`
answer, which treats the secret as missing. Webhook deliveries, Discord's bot
list, and Discord's memory replies read secrets this way, so a delivery during a
rotation verifies with the new key instead of failing.

[`credential_sweeper`](../packages/albedo_sdk/src/albedo_sdk/credential_sweeper.gleam)
cleans up what those steps cannot. A session deletion cascades rows away without
running extension code, and a crash can stop between the two writes. Each
extension that stages secrets starts a sweeper owned by its store. The sweeper
runs `credentials.sweep` at startup and every 60 seconds. A sweep takes the
settings lock, reads the live rows, and drops every secret that no row selects.
Because each `replace` holds that lock until its cleanup, a sweep never sees a
secret that an operation is still committing, and no clock or grace period
decides what stays. Row IDs are never reused, so a missing row's secrets can
never be selected again.

Session moves export these columns redacted, as a random reference that names no
secret. A move from an older build carries the secret itself. Each extension's
transfer `activate` therefore writes a fresh `credentials.unusable()` reference
into both the secret column and its marker of every imported row, in one update,
whatever the import wrote there. While a session is importing, creating or
rotating its hooks or setting its bots' tokens returns `Conflict`, so no secret
saved during the import is overwritten at activation.

Webhook hooks also export turned off (`Adapter.disabled`), because a build from
before staged references reads the column as the key and acts on a hook only
while it is on. The exporter applies `disabled`, so a move from a source built
before this rule imports its hooks with `enabled` as the source had it. Such a
hook stays on, but its key is unusable, so it refuses every delivery until its
secret is rotated. Discord bots are not turned off: Discord refuses a login with
an unguessable token.

A build from before staged references refuses a home this build has upgraded,
because the `webhooks_secret_ref` and `discord_token_ref` migrations that add
the marker columns are [breaking](migrations.md). It also refuses an archive
from this build, because its tables lack the marker columns.

A moved bot or webhook works again only after its token is entered or its secret
is rotated on the destination daemon, and a hook exported off must also be
turned on. The destination names each imported bot and hook, with its id, in the
move's `lost` notes, so a move from a build that listed no bindings still shows
them, and rows of one name from different sessions stay apart. The terminal and
web move checklists show these notes under the target's name before the move
finishes. Do not store `""` in these columns. A build from before staged
references would accept a blank key.

## Custom Anthropic gateways

[`anthropic-api`](../extensions/anthropic_api/README.md) connects bearer-token
key accounts to custom Anthropic Messages gateways (`<root>/messages` and
`<root>/models`). It shares adaptive-thinking encoding while keeping
Claude-specific auth, tool aliases, uploads, and cache policy in
[`claude`](../extensions/claude/README.md). Native blocks replay only under
matching provider details and unchanged text and calls, and budgeted thinking
rejects forced tool choices before transport. See
[cache warming](../extensions/warm/README.md),
[model lists](models.md#model-lists), and
[provider requests](provider-requests.md).

## Accounts

[`auth_accounts`](../packages/albedo_sdk/src/albedo_sdk/auth_accounts.gleam)
builds the account projection used by the auth API. It includes saved OAuth and
key accounts and environment key accounts, together with profiles that select or
rotate through them. The projection exposes account metadata, not the credential
value. Each sign-in also carries the `email` and `plan` reported by its login's
`oauth.Account` descriptor (`null` when unknown), along with `needs_sign_in`,
which reflects the shared `needsSignIn` mark, a `suspended` mark on the saved
credential, or a descriptor's own `needs_sign_in`. Keys never carry them.
Descriptors report only what the provider said, so never guess an email or plan.
`expires_at` is when an account's key stops working, as the extension that saved
it reported it, and `null` when unknown; today only a nexus key read from the
CLI has one. Clients show an expired key as needing a sign-in.

Every account in `creds.json` is `saved` in the projection, even a key whose
credential records where it came from, such as a nexus key read from the CLI.
Only environment accounts are `env`. Environment accounts cannot be renamed
through `rename_account`. A hand-edited key account without an ID, or without a
label and a key that is a string or a list of byte values, is left out of the
projection rather than failing it. A byte-list key keeps the label of its bytes.

`remove_account` signs an account out and never refuses a saved one. A profile
pinned to it by `accountId` goes back to automatic selection, and the removed
account leaves every `accountIds` list (any empty list is removed). Only
environment accounts are refused (`account_external`).

The last account of a service with a model sign-in takes the service's profiles
with it, just as the first sign-in created one. A service has no accounts left
when its store in `creds.json` is empty and no environment key account names it.
Each profile of the extension that names no other account and holds no key of
its own (either in the profile or saved for it) is removed in the same commit.
Any default naming a removed profile is cleared as if a client removed it. A
session on a removed profile keeps its history and holds new input
(`session provider is not configured`) until it is given another model.

A provider without a sign-in, such as `openai`, keeps its profiles when a key
account is removed because they hold an endpoint the user wrote. The ChatGPT
model list cached for the account stays in its file and
[is no longer offered](models.md#model-lists).

`put_key` checks the provider, UUIDv7 identity, endpoint, key, and label before
saving a key account. The endpoint must be an HTTP or HTTPS URL with a host and
without credentials, query, or fragment. Duplicate keys at the same provider and
endpoint produce `key_exists`. Conflicting identity content produces `conflict`.

## Typed key accounts

[`key_accounts.gleam`](../packages/albedo_sdk/src/albedo_sdk/key_accounts.gleam)
selects profile-bound key accounts for OpenAI, Anthropic-compatible, Perplexity,
Mistral, and Google AI Studio model requests. `Profile` supplies the home,
credential store, and profile name. `select` returns an opaque `Account`
snapshot with its identity, original endpoint, key, and label. Keep that
snapshot beside the request client and pass it to `mark_limited` after a limit
response. Do not rediscover the attempted account by its secret.

`key_accounts.pool` pairs each account with its client, and `upstream` retains
that account's served label. Providers supply selection, client construction,
and their wire send. Effective endpoint and key equality prevents repeating the
same transport.

Selection preserves inline profile keys, explicit account membership, and
environment discovery. `key_accounts.select_with` owns the choice between a
profile binding, a provider's environment fallback, and saved keys for an
unbound profile. For an unbound profile, the provider supplies its endpoint
filter and environment candidates. A saved selection outranks other saved keys
and available keys outrank limited ones. `key_accounts.anonymous` constructs an
unauthenticated snapshot with an empty key and label that is never written or
marked in `creds.json`. OpenAI's
[account selection](../extensions/openai/src/albedo_ext_openai/accounts.gleam)
uses it when an unbound profile has no inline key or matching environment
variable and targets a valid custom endpoint outside `api.openai.com` and
`chatgpt.com`. OpenCode Zen retains its public lane when it has no key. Exa
accepts a saved key for its endpoint and still reads a legacy `exa.apiKey`.
Session affinity is daemon-wide, as [rotation](#rotation) describes.

### KeyEnvironment lookups

Environment discovery reads the variables named by the profile's account IDs.
OpenCode Go and Mistral also name their own variables. Other key stores ask a
[`key_environment.KeyEnvironment`](../packages/albedo_sdk/src/albedo_sdk/key_environment.gleam)
passed in by the caller. The [runtime](../apps/albedo/src/albedo/runtime.gleam)
composes one from the `KeyEnvironmentPlugin` lookups of every declared
extension, quarantined ones included, and `runtime.key_environment` returns it.

The `models` extension contributes the variables its cached models.dev catalog
names for the endpoint host.
[AI Studio](../extensions/google_ai_studio/src/albedo_ext_google_ai_studio/accounts.gleam)
names `GOOGLE_API_KEY` and `GEMINI_API_KEY` for its native endpoint. Discovery
combines the catalog, self-named, and profile-referenced variables, then sorts
and deduplicates them. Without the `models` extension, discovery still includes
variables named by other extensions and profile references.

The `KeyEnvironment` value reaches each reader explicitly:

- Providers read `ModelContext.keys` and pass it in `key_accounts.Profile`,
  `key_accounts.environment_keys`, and `credentials.candidates`.
- Catalogs receive it as the third argument of `ModelCatalog.list`.
- Quota sources receive it in `usage_feed.Source.accounts` and `profile`.
- The daemon passes it to `auth_accounts.auth_snapshot`, `account_overview`,
  `rename_account`, `remove_account`, and the settings patch.

Do not keep lookups in process-wide state. A reader without a runtime takes the
value as an argument from its caller. `key_environment.empty()` is only for a
caller that reads no store relying on catalog lookups, such as Claude search.

### Limits and provider policies

`key_accounts.gleam` validates saved identity, key, and original endpoint under
the settings lock before recording a limit. Deleted or replaced credentials are
refused without marking the replacement. Renaming is allowed, and an in-flight
request retains its captured label. A snapshot is not a revocation lease, so it
cannot prevent an already selected request from using a subsequently deleted
key.

A saved account records a limit on one meter in `limitedMeters`, or in
`limitedUntil` when the limit named no meter. A `limitedUntil` mark limits the
whole account, so a meter's limit ends at the later of the two
([`accounts.until_of`](../packages/albedo_sdk/src/albedo_sdk/accounts.gleam)).

Environment and inline limits use the process registry in
[`accounts.gleam`](../packages/albedo_sdk/src/albedo_sdk/accounts.gleam) rather
than credential persistence. Environment marking rechecks the captured variable,
and inline marking rechecks the profile credential. Inline resolution reloads
its noted cooldown. Registry limits remain scoped by store and account identity,
and affinity remains scoped by store and session.

Perplexity's
[model account policy](../extensions/perplexity/src/albedo_ext_perplexity/accounts.gleam)
uses the account endpoint, profile endpoint, `PERPLEXITY_BASE_URL`, then the
default endpoint. Its explicit `PERPLEXITY_API_KEY` fallback retains its
captured identity and label, with transient limits. Environment values are never
written to credentials. Search and catalog discovery use the typed discovery
policy in the same module.

Follow the shared
[provider and retry rules](contributing.md#preserve-provider-and-retry-boundaries)
when extending these APIs.

Mistral keeps its plain-profile policy in
[`mistral/accounts.gleam`](../extensions/mistral/src/albedo_ext_mistral/accounts.gleam).
Only endpoint-compatible saved keys are candidates, selected saved keys take
precedence, and environment candidates follow. Explicit bindings use the shared
selection path, and both paths carry the consumed snapshot for labels and
limits.

Zen's
[account policy](../extensions/opencode_zen/src/albedo_ext_opencode_zen/accounts.gleam)
retains its endpoint aliases and environment precedence. It does not join a
rotating key-account pool because free-lane selection stays request-owned.
Malformed named profiles are refused rather than falling back to another
credential source.

## Stored credentials and renewal

[`credentials.gleam`](../packages/albedo_sdk/src/albedo_sdk/credentials.gleam)
exposes opaque `Stored(a)` snapshots. Providers supply a decoder and retain
their own credential types, identity rules, expiry policy, and HTTP protocol.
Decoders use `lenient_text` for string fields that older stored credentials may
hold as another type, and `/login` listings use `text` to read one string field
from a raw credential. Both read a missing or non-string field as `""`. Account
reads and binding do not establish session affinity, whereas `remember` does. A
separate read followed by binding is a snapshot, not a transaction across both
operations.

Login identity projections in
[`claude/accounts`](../extensions/claude/src/albedo_ext_claude/accounts.gleam)
and
[`opencode_go/accounts`](../extensions/opencode_go/src/albedo_ext_opencode_go/accounts.gleam)
can display incomplete legacy rows. A non-string refresh value is treated as
empty for this projection. Claude retains a present account ID or email.
OpenCode Go preserves field presence when choosing its token fallback. Listing a
row does not make its credentials usable for a request or bypass renewal
validation.

`stored_renew` allows one renewal at a time per home, credential store, and
account. It rereads the captured account under the settings lock, releases the
lock for the provider exchange, and reacquires it to compare and persist the
patch. Concurrent metadata survives the merge. When credential material changes
during the exchange, it rereads and reevaluates the current credential before
trying again. If the account was removed or replaced, renewal can fail. Honcho
and MCP return a persistence failure when they cannot save a rotated token.

A concurrent successful refresh can replace both tokens. Provider callbacks
accept a current fresh record with the same identity and refuse a changed
refresh secret on a still-stale record. This check does not distinguish a
legitimate refresh from an external replacement that preserves the same identity
and supplies a fresh token. A snapshot is not a revocation lease.

Keep the returned snapshot beside the transport that consumes it. `mark` and
`expire` require the captured identity and authentication material to still
match, so they do not mark a replacement credential. Inline and environment
limits remain transient, with their source rechecked before recording a limit.
Immutable labels and process-local served-account reporting survive the stream
helper boundary.
[`rotation.Pool`](../packages/albedo_sdk/src/albedo_sdk/rotation.gleam) owns
retry budgets. Claude's one-time 401 renewal uses that owner without adding 429
hopping.

[`google_oauth.gleam`](../packages/albedo_sdk/src/albedo_sdk/google_oauth.gleam)
shares Google's token protocol between model and service accounts. Provider
modules retain project provisioning, entitlement checks, cache policy, and
request encoding. [Quota](quota.md) uses typed provider projections and the same
renewal path, without session selection or sign-in. Failed renewal retains the
account for a failed-authentication reading when its stored access token remains
usable as an input to the feed.

A saved credential can carry a `suspended` object, which the removed Antigravity
extension recorded when Google suspended an account.
[`credential_store`](../packages/albedo_sdk/src/albedo_sdk/credential_store.gleam)
still reads it as needing a new sign-in, and nothing writes it now. `/auth`
reports a suspended account as `needs_sign_in`.

## Rotation

A profile's `accountIds` lists the accounts it uses, in order, and its
`rotation` says how. `credential_store.binding` reads both under the settings
lock and returns the bound accounts with a `credential_store.Rotation`.
`credentials.bound` keeps it on the snapshots and `credentials.order` passes it
to `accounts.arrange_by`. Key pools read it through `key_accounts.select`. A
profile with a pin, or with neither a pin nor a list, is `Automatic`, meaning
its one account (or the provider's selected or first one) ordered as before:

- `failover` (the default, also used for an absent, null, or unknown value)
  starts a new session on the first ready account in list order.
- `spread` starts a new session on the ready account given to a session longest
  ago, so sessions and agents take turns.
- `first` binds only the list's first account. A limit is waited out or fails,
  just as for a pin.

In every mode, a session keeps the account it was given for the daemon's
lifetime so its prompt cache stays warm. It leaves the account only when the
account is limited or needs sign-in, and then stays on the account it moved to.
Requests never rebalance a session.

`accounts.remember` records the session's account in a daemon-wide ETS table
scoped by store and session, and stamps when each account was last given to a
session (which `spread` orders by). Deleting a session or closing an agent calls
`accounts.forget_session`, so the affinity table holds at most one entry per
store for each session that is neither deleted nor closed (an unloaded idle
session keeps its account). Signing an account out calls
`accounts.forget_account` with its public id and login identity, so the stamp
table holds at most one entry per saved account and store. Limited accounts
follow the ready ones, soonest reset first. The selected flag is not read for a
list.

A provider can lift a limit before the reset it named, and only a request finds
out. Each mark records when it was made as `limitedAt` (the registry limits of
environment and inline keys keep the time beside the end). A limited account
whose mark is at least `accounts.probe_interval` (ten minutes) old, or has no
`limitedAt`, is due: it goes before the other limited accounts, and
`accounts.ready` counts it as room, so a request that hits a limit moves to it
instead of failing. The interval is when a limited account becomes eligible for
another try, not a cap on requests: a due account that answers with another
limit gets a fresh mark, but a session's first request can still go to a freshly
marked account when every account is limited, and concurrent sessions can pick
the same due account. `limitedAt` is per account: a meter mark also delays the
other meters' next try, and a success on another meter lifts nothing until a
snapshot taken after that mark.

When a request succeeds, `rotation.stream` calls the pool's `succeeded`, which
calls `credentials.lift` or `key_accounts.lift`. These drop the limit the
snapshot was selected under for its meter, and the account-wide `limitedUntil`
with it, unless the account's mark has changed since: another end, or the same
end recorded again with a newer `limitedAt`. A snapshot that was not limited
reads and writes nothing. `DELETE /auth/accounts/{account_id}/limit`
(`auth_accounts.clear_limit`) drops every mark of a saved account and the
registry limit of an environment account by hand.

Every mode, `Automatic` included, leaves out an account that needs sign-in.
`credentials.refuse` sets `needsSignIn` on the captured saved credential under
the settings lock when the provider definitively refuses it.
`credentials.refused` matches a 401 or a 400 `invalid_grant` from the token
endpoint on renewal (for Claude, ChatGPT, and Google renewals through
`google_oauth`), as well as a ChatGPT 401 on a model request for a profile that
names its accounts. Other renewal failures never mark `needsSignIn`. A
credential replaced or removed since capture is left alone, and a fresh sign-in
replaces the record and clears the mark.

A Claude sign-in's limit comes from two places. First, the
[quota poller](quota.md)'s `heal` marks the account until the latest reset of a
window reported at 100 percent, so new sessions pass over it before a request is
refused. A report with room never clears a mark; a success on the account does.
Second, a 429 marks it from the response headers, which the model stream's
[HTTP pump](../packages/albedo_model_stream/src/albedo_model_stream/http.gleam)
hands the wire as a `RefusalHeaders` event. `claude/accounts.limit_until` picks
the reset timestamp (epoch seconds) in this order:

1. the latest reset of the windows named by a `rejected`
   `anthropic-ratelimit-unified-status` (`anthropic-ratelimit-unified-5h-status`
   and `-7d-status` with their `-reset` headers)
2. `anthropic-ratelimit-unified-reset`
3. `retry-after`
4. one minute from now

These header names come from Anthropic's rate-limit documentation, not from
captured responses. After a 429, the request moves to another ready account of
the profile because the session would move there on its next turn and its prompt
cache is lost either way. A Claude 429 is never waited out.

## Sign-in

[`oauth.gleam`](../packages/albedo_sdk/src/albedo_sdk/oauth.gleam) defines the
sign-in declarations (`Login`, `Callback`, `DeviceFlow`, `Grant`, and `Keep`).
Provider extensions own their token exchanges and account projection. The login
label names the service (for example, **GitHub Copilot**). Clients use it in
pickers and supply the **sign in** action.

[`oauth_flows.gleam`](../packages/albedo_sdk/src/albedo_sdk/oauth_flows.gleam)
runs sign-ins. Its `Service` is an opaque handle to one owner process. The
daemon starts it in
[`server.main`](../apps/albedo/src/albedo/lifecycle/server.gleam), linked to the
daemon, and passes it in `registry.Config.oauth`.
[`http_auth`](../apps/albedo/src/albedo/http/connections/http_auth.gleam) is its
only caller. It calls `start_identified`, `get_identified`, `input_identified`,
and `cancel_identified` with that handle. Nothing finds the owner by name. Pass
the handle to any new caller instead of starting a second service, which would
not see the first one's live flows. Extensions never receive it. They declare a
`Login`, and the service runs that declaration's callbacks inside the flow
process.

### Flow admission, listener, and loopback

The owner serializes admission, input, cancellation, and completion. It keeps
durable records in `oauth-logins.json` under the settings lock. Each record
holds a keyed digest of the submitted intent and safe flow metadata, never
submitted values. At most eight sign-ins are active at once. A flow waits five
minutes for the browser or a pasted code, and a finished record stays readable
for fifteen minutes.

[`oauth_answer`](../packages/albedo_sdk/src/albedo_sdk/oauth_answer.gleam)
decides what a callback or pasted input means. A browser callback is a flow's
answer only when it carries the flow's `state`, an error as much as a code, so
another page cannot end a sign-in. A pasted redirect address or query string is
read as the callback it is, under the same rules, `iss` included; `code#state`
must carry the flow's state too. A code alone is taken only by a sign-in started
with flow `manual` (`oauth_flows.Manual`), whose provider page may show nothing
else, and neither it nor `code#state` from a login whose authorization server
promised `iss`, since neither carries one. A paste the flow cannot take does not
end it: the flow reports why as its progress and waits for another. `http_auth`
passes the flow the request names, and refuses one the login does not offer
(`oauth.flows`): a device login offers only its own, a `Paste` login (whose own
client prints the page and takes the pasted code, opening no listener) only the
manual flow, and a login that names its authorization server, as an MCP server's
does, no manual flow.

A `Paste` flow opens no loopback listener: it calls the login's `authorize` for
the url its client printed, waits for the pasted code as a manual flow does, and
gives the code to `exchange`, which hands it to that client and reads back what
the client stored.

Each flow process owns the listening socket of its loopback callback listener,
[`albedo_oauth/listener`](../packages/albedo_oauth/src/albedo_oauth/listener.gleam),
a small HTTP/1.1 server over `gen_tcp` that serves the pages `oauth_flows`
passes to it. A process linked to the flow accepts connections, and each
connection is answered by its own process linked to that loop.

The listener answers only a `GET` with one `Host`, the redirect's own host and
port, so a page that rebinds its name to the loopback address cannot deliver or
read a callback, and refuses a query that repeats `code`, `state`, `error` or
`iss` (OAuth 2.1 section 3.1). It reads at most 64 KiB of headers in all, 64 of
them, and no line is bounded below that, since a browser sends a long `Cookie`
line for `localhost` when development servers there set many. It gives a
connection ten seconds to send its request, and sends its page with
`Cache-Control: no-store`, `Referrer-Policy: no-referrer` and
`X-Frame-Options: DENY`. A connection writes its whole page and closes before
its query reaches the flow, so a callback that ends the flow cannot cut off the
browser's page. The flow closes the listening socket before the code exchange,
which stops new accepts while letting accepted connections finish. A killed or
crashed flow takes the accept loop and its connections with it. Do not give the
listener process names or other per-start atoms because sign-ins can repeat
without bound.

While the preferred port is in use, the listener tries the `Callback`'s
`fallbacks` in order, where 0 is any free port. List only ports the provider
accepts a redirect to. When none is free the sign-in fails and names the ports
it tried. Other bind failures fail the sign-in at once. The listener binds
`127.0.0.1`. A `localhost` redirect, which Claude's registration requires, also
binds `::1` on the same port when the machine has IPv6 because a browser may
resolve `localhost` to `::1` first and never fall back. A redirect that names
`127.0.0.1` does not open `::1`. Prefer a `127.0.0.1` redirect where the
provider allows one.

ChatGPT's Codex sign-in uses the Codex CLI's `/oauth/authorize` and
`/oauth/token` endpoints and its `http://127.0.0.1:1455/auth/callback` redirect,
or port 1457 while 1455 is in use, the two ports OpenAI allows. Keep them
matched to the current Codex CLI. OpenAI registers that client for the CLI, and
an unrecognized request fails sign-in with a client and redirect mismatch.

The flow asks the owner to commit the credential and its completed record in one
settings group. A restart keeps completed records, while any sign-in that was
still live before the restart reads as failed with `daemon_restarted`.

`exchange` receives the `Grant` with `issuer` set to the `iss` carried by the
authorization response (RFC 9207), from either the browser callback or a pasted
callback URL. `authorize` sees `None`. A `Login` whose `issuer` names its
authorization server takes a browser callback, an error as much as a code, only
when its `iss` is that server's, or absent from a server that did not promise
one. A callback that carries the flow's `state` but fails that check is a mix-up
(RFC 9207): the sign-in fails at once, its `error` is never acted on, and
clients are told "The answer came from another authorization server." A callback
without the flow's `state` stays ignored. An error's text is cut to 256
characters before the failure is logged.

### Device flows and account identity

An RFC 8628 `DeviceFlow` runs through
[`albedo_oauth/device`](../packages/albedo_oauth/src/albedo_oauth/device.gleam).
`oauth.device_start` encodes the request bodies and supplies Albedo's transport
wiring. Requests go through
[`sdk/http`](../packages/albedo_sdk/src/albedo_sdk/http.gleam) under the flow's
network route. Before each poll, the flow reports the declared progress text and
waits its interval (unscaled) or until submitted input wakes it. The provider's
`credential` builds the account from the whole token response, and each typed
failure is worded in `oauth.gleam`.

A model sign-in that creates a new account joins its service in the same
settings group as the credential through `auth_accounts.joined`. Each profile of
the extension with `accountIds` gains the account at the end. Each profile with
neither a pin, a list, nor a saved key rotates through every saved sign-in of
the store in file order. A new or repeated model sign-in repairs a stale
`accountId` on a profile of that extension when the sign-in is the only account
in its store. This lets a restored profile use the new account after the old
credentials were lost. Environment pins, keyed profiles and pins with multiple
accounts to choose from stay unchanged. A repeat sign-in preserves rotation
membership and order. See
[auth_accounts](../packages/albedo_sdk/src/albedo_sdk/auth_accounts.gleam) and
[oauth_flows](../packages/albedo_sdk/src/albedo_sdk/oauth_flows.gleam).

When no profile uses the extension, the sign-in creates one named after it
(`name`, `name-2`, and so on) with `rotation: failover`, and makes it the
default when no default is set. Its model is the first one listed by the
extension's catalog, matching what clients pick, and its protocol is the one the
adapter takes. The flow requests the model outside the settings lock only when
no profile uses the extension. ChatGPT uses its newly exchanged credential to
refresh that account's catalog before the account is saved. Other model sign-ins
use the catalog supplied by `http_auth`. With no listed model, the credential is
saved without a profile. Signing in again creates the missing profile when the
catalog offers a model. An empty configuration object reports that the provider
is not configured.

A descriptor's `id` names the account, and signing in again replaces a saved
account only when the IDs are equal. Replacement swaps the credential while the
account keeps its public ID, label, and place in every list. An account
represents a user in a workspace or organization, never an email. Several
accounts can share one email, such as personal and business ChatGPT workspaces
on one email, or a workspace holding several people:

- **ChatGPT** names the account `<user>@<workspace>` from the token's
  `chatgpt_user_id` (else its `sub`, else the stored account user id) and its
  `chatgpt_account_id`.
- **Claude** names it `<account UUID>:<organization UUID>` from the account
  profile read at sign-in. Older sign-ins named by a token fingerprint record
  `accountUuid` and `organizationUuid` on their first request
  (`claude/accounts.record_subscription`) and switch to that descriptor ID, so a
  later sign-in to the same subscription replaces it in place. A legacy sign-in
  that has not recorded those IDs is never matched, and signing in again adds a
  new account.
- **Google (Colab)** names it by its email, which a Google account owns alone.

A new account is labelled with its email. When another account of the provider
already has that email, the label adds the first distinguishing detail not
already used by another account. It checks in order for the workspace or
organization name reported by the descriptor (`workspace`, or Claude's
organization name also shown as its detail), the plan, or `#N`. Existing
accounts are never renamed, and a renamed account keeps its label when signed in
again.

Mistral's
[sign-in policy](../extensions/mistral/src/albedo_ext_mistral/sign_in.gleam)
uses the custom `oauth.Device` callback rather than RFC 8628 `DeviceFlow`. It
validates returned console URLs before polling or exchanging the token, keeps
the PKCE verifier through exchange, and saves the minted key in the existing
key-account format. Polls wait three seconds, with submitted input waking the
wait early. A pending response resets the consecutive failure count, and the
third transport or non-success status failure ends the attempt. Terminal
provider states and malformed success responses end it immediately.

The initial future `expires_at` is converted from wall time to a monotonic
duration. Missing, malformed, or past values use ten minutes. Expiry is checked
before each wait, preserving a poll already admitted before the deadline. The
deadline duration and waits use the same test timer scale.
`oauth.wait_for_input` consumes one input wake in the completion worker. The
sign-in service delivers input to the flow process itself, so the worker needs
no handle to wait. The service terminates that worker on cancellation, including
during waits and HTTP calls. Keep provider polling policy in the extension
rather than adding another lifecycle owner.

A `LoginResolverPlugin` names sign-ins at request time and supplies `keep`.
[`http_auth`](../apps/albedo/src/albedo/http/connections/http_auth.gleam)
resolves these through the installed extensions, enabled or not, and passes
`keep` to `oauth_flows.start_identified`. The sign-in service then calls `keep`
under the settings lock instead of storing a provider account. The sign-in's
public id is its login's `store` key. Keep `keep` pure. A resolver also names
the provider the sign-in shows (`oauth.Resolved`): the login's `provider` in
every answer and the log line of a failed sign-in use it, while its record keeps
the exact provider for `keep`. A caller that resolves a sign-in itself, as the
ACP session route does for an editor's MCP server, starts it with
`http_auth.start_resolved` and its own `keep`. An editor server's provider is
`mcp-editor:<identity>`, the digest of its workspace and canonical URL, and it
shows as `mcp-editor:<origin>`, since the URL's path and query may hold secrets;
its record in `oauth-logins.json` (mode `0600`) holds the URL only inside the
authorization link, which a client polling the login must be able to show.
Clients match a started login on its id, never on the provider they asked for.
MCP resource-bound OAuth and cloud signing and process authentication retain
their separate owners, and ordinary credential snapshots do not replace their
contracts.

### Terms warnings

A provider whose terms forbid sign-in outside its own apps sets `terms` on its
`oauth.Login`. Claude, whose subscription sign-in passes as Claude Code, sets
it. `GET /auth` lists it on the sign-in with notice ID `terms:<provider>`, while
other sign-ins carry `null`. The copy lives in the provider extension, not in
the clients.

The Antigravity extension, which signed in as Google's Antigravity IDE, was
removed for this reason. A profile that names it is kept and says so when it is
used. See [removed provider extensions](models.md#removed-provider-extensions).

Clients show the warning before every sign-in to such a provider, with **back**
and **sign in anyway** actions. They show it again before the first message on a
profile that uses the sign-in (meaning a profile of that extension without an
API key), and then never again. Sending records the ID in the `ui` group's
`dismissed_notices`, which every client reads. Editing the message instead puts
it back in the composer and records nothing. The terminal holds the message in
[`warning.go`](../cli/internal/tui/screens/terms/warning.go) and
[`commands.go`](../cli/internal/tui/commands.go), and the web client uses
[`terms.svelte.ts`](../web/src/lib/runtime/terms.svelte.ts) and
[`TermsDialog.svelte`](../web/src/lib/TermsDialog.svelte). Messages sent by
agents, schedules, or other non-human callers are never held.

## Service and catalog reads

[`credentials.gleam`](../packages/albedo_sdk/src/albedo_sdk/credentials.gleam)
supplies typed read-only profile, stored-key, and service-section projections.
Provider discovery does not establish session affinity. OAuth discovery can
renew stored credentials or mint cached session tokens. Keep credential values
out of diagnostics and public responses.

OpenAI catalog discovery permits anonymous requests and tries matching inline,
saved, then environment keys. Perplexity discovery tries the active matching
profile first, other matching profiles, saved keys, then its environment key.
Search uses that policy without an endpoint restriction. Mistral catalogs use
endpoint-compatible selected saved keys, then its environment keys. These
policies live in each provider's `accounts.gleam`, not in a universal resolver.

Exa reads its `exa.apiKey` service section through `credentials.service`. Photon
reads its pairing secrets from `$ALBEDO_HOME/photon.json` inside the settings
lock after verifying via `albedo_file/info.read_link` that the path is a bounded
regular file without group or world permissions (`mode & 0o077 == 0`); symlinks
and group/world-readable files are refused without falling back to environment
variables. [`http.gleam`](../packages/albedo_sdk/src/albedo_sdk/http.gleam)
sends ordinary GET and JSON POST requests with explicit request and connect
timeouts through
[`albedo_http/buffered`](../packages/albedo_http/src/albedo_http/buffered.gleam)
under the caller's route. Streaming, provider status interpretation, and
authentication policy remain with their existing owners. MCP credentials retain
their stricter permission checks and resource-bound OAuth owner, so ordinary
service reads do not replace that contract.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Models catalog](models.md)
- [Persisted settings](settings.md)
