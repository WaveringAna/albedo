# Quota

The daemon polls supported accounts for provider-reported quota readings. These
readings are separate from the token usage recorded for
[provider requests](provider-requests.md).
[`quota.gleam`](../apps/albedo/src/albedo/platform/accounts/quota.gleam) owns
discovery, storage, and queries, and runs the schedule decided by
[`quota_schedule.gleam`](../apps/albedo/src/albedo/platform/accounts/quota_schedule.gleam).
The schedule is pure. The poller passes each tick, discovery event, and finished
poll with the current time to the schedule, then starts the discovery and polls
that the schedule returns. Keep scheduling rules in `quota_schedule.gleam`, not
in the actor.

## Accounts

Provider extensions supply the accounts through `QuotaPlugin` sources. The
[daemon server](../apps/albedo/src/albedo/lifecycle/server.gleam) passes every
installed source to the poller, enabled or not, with the runtime's key
environment. The poller hands that value to each source so key profiles find
environment keys. `enumerate` collects each source's sign-in accounts first. It
then asks the source of the extension each saved profile names for that
profile's target. A target includes a provider, a non-secret account label, and
credentials for the fetch. Discovery and individual polls run outside the poller
actor. See
[`enumerate` and `run_effect`](../apps/albedo/src/albedo/platform/accounts/quota.gleam),
[provider contributions](plugins.md#provider-account-and-profile-contributions),
and [authentication](auth.md).

These extensions contribute sources today:

- Claude, Codex, and OpenCode Go poll their sign-in accounts as `anthropic`,
  `openai-codex`, and `opencode-go`.
- GitHub Copilot polls each stored account (device sign-in, pasted token) as
  `github-copilot`, with the GitHub token itself. A Copilot profile polls its
  bound or first candidate, else the environment key it resolves to.
- An OpenCode Go key profile polls the first key it resolves to.
- An OpenAI-compatible profile polls the feed its endpoint host names. The
  [OpenAI extension](../extensions/openai/src/albedo_ext_openai/extension.gleam)
  maps the Hyper, DeepSeek, and Alibaba hosts. On `api.z.ai` it selects the
  [Z.ai feed](usage-feed.md#reading-limits) for the Coding Plan endpoint
  `/api/coding/paas/v4` only. Standard API profiles share that host.

## Cadence

The `quota` section of `extensions.json` defaults to `enabled: true`,
`pollSeconds: 600`, and `busyPollSeconds: 120`. The poller reloads settings each
round. It clamps the ordinary interval to 1 through 86,400 seconds and the busy
interval to 1 through the ordinary interval.

A successful report uses the busy interval if a limit is at least 80 percent
used or resets within the next 15 minutes. Failed polls use exponential backoff
based on the ordinary interval, with the exponent capped at six and the wait
capped at one hour. When discovery removes an account, its in-flight poll can
finish and record its reading. Only accounts still listed by discovery are
scheduled again.

Disabling the poller clears listings and backoff but keeps running polls
reserved. The poller matches each reply or crash to its worker before allowing
another poll of that account. If discovery spans a disabled tick or returns
while disabled, its [outcome](metrics.md#account-pressure-and-retry-layers)
still counts but cannot restore the listing. Discovery can run again on its
usual cadence. See
[`load_settings` and `is_busy`](../apps/albedo/src/albedo/platform/accounts/quota.gleam),
and
[`tick`, `polled`, and `wait_seconds`](../apps/albedo/src/albedo/platform/accounts/quota_schedule.gleam).

## Readings

`record` stores one row per reported limit, or an error row with an empty limit
ID when a report has no limits. All rows from one poll commit together, and if a
limit cannot be stored, the writer rolls back the poll. Every returned report
then runs its source's `heal`. Claude's heal marks a sign-in until the latest
reset of a window at 100 percent and never clears a mark (see
[rotation](auth.md#rotation)).

The recorded reading is the provider report, not an independently measured
balance. See
[`run` and `record`](../apps/albedo/src/albedo/platform/accounts/quota.gleam).

## Reading them back

[`latest`](../apps/albedo/src/albedo/platform/accounts/quota.gleam) returns the
latest row for each account, provider, and limit. It suppresses an empty-limit
error row after a newer real limit reading for that account and provider.
`history` returns newest-first rows with an ID cursor and can filter a provider,
account, and limit trail.
[`http_resources`](../apps/albedo/src/albedo/http/configuration/http_resources.gleam)
serves them as `GET /usage/quota` and `GET /usage/quota/history`; the
`GET /server` handshake carries neither.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Usage feed](usage-feed.md)
- [Provider requests](provider-requests.md)
