# Usage feed

The [quota poller](quota.md) calls
[`poll.fetch(provider, credential, now_ms)`](../packages/albedo_sdk/src/albedo_sdk/usage_feed/poll.gleam)
once per account in a worker under the provider's network route. Callers of
`albedo_sdk/usage_feed.fetch` should import `albedo_sdk/usage_feed/poll` and
call `poll.fetch` with the same arguments and result type. Each feed runs in
Gleam. The [SDK](../packages/albedo_sdk/src/albedo_sdk/usage_feed.gleam) defines
`Source`, `Target`, `Report`, and `Limit`. Extensions supply the provider ID,
account label and credential. Supply the current access token and account
metadata for OAuth. Keep refresh tokens in the extension. Never log credentials,
requests or response bodies.

## Requests and errors

[`usage_feed.http_request`](../packages/albedo_sdk/src/albedo_sdk/usage_feed.gleam)
uses [SDK HTTP](../packages/albedo_sdk/src/albedo_sdk/http.gleam) with a
30-second request timeout and a 10-second connection timeout. It moves the
content type into the request body, defaulting to `application/json`. A
transport failure gives the feed status zero and a reason. Unsupported methods
give `invalid_method`. For invalid UTF-8, decode only the first 200 bytes
lossily for the reason. Decoding the entire refused body can consume unbounded
time and memory.

[Provider errors](../packages/albedo_sdk/src/albedo_sdk/usage_feed/poll.gleam)
return `Ok(Report(error: Some(...)))`, including an unknown provider, an HTTP
failure or malformed JSON. The
[poller](../apps/albedo/src/albedo/platform/accounts/quota.gleam) records the
reading and runs the source's healing callback before scheduling the next poll.
A failed poll backs off.

The [poll](../packages/albedo_sdk/src/albedo_sdk/usage_feed/poll.gleam) allows
less than 8 MiB for the credential JSON and all response bodies combined. It
checks buffered responses before parsing them. Exceeding the budget returns a
driver error and skips healing, even when the last response was optional. The
budget counts the actual bytes without a replay envelope.

## Reading limits

[Shared fields](../packages/albedo_sdk/src/albedo_sdk/usage_feed/fields.gleam)
accept numeric strings and normalize reset times to epoch milliseconds.
[Readings](../packages/albedo_sdk/src/albedo_sdk/usage_feed/reading.gleam) clamp
percentages to 0 through 100. The default status is `unknown` without a
percentage, `warning` at 90 percent and `exhausted` at 100 percent. Keep limit
IDs stable across polls because the history groups by ID. Use `Limit.used_text`
for a display amount with no denominator, and leave `used_percent` absent.

- [Anthropic](../packages/albedo_sdk/src/albedo_sdk/usage_feed/anthropic.gleam)
  reads usage and profile, including scoped windows and extra credits.
- [Codex](../packages/albedo_sdk/src/albedo_sdk/usage_feed/codex.gleam) uses
  account metadata or token claims and keys additional windows by metered
  feature. Relative resets use the poll's supplied time.
- [GitHub Copilot](../packages/albedo_sdk/src/albedo_sdk/usage_feed/github_copilot.gleam)
  reads seat quotas from `/copilot_internal/user`. It reports credits used as
  text for an organization pool without a seat allowance. A blocked pool reports
  100 percent used.
- [OpenCode Go and DeepSeek](../packages/albedo_sdk/src/albedo_sdk/usage_feed/subscriptions.gleam)
  read fixed windows and a pay-as-you-go balance respectively. A balance alone
  supplies no percentage window.
- [Hyper](../packages/albedo_sdk/src/albedo_sdk/usage_feed/hyper.gleam) selects
  a team before fetching billing and members. A failed member lookup leaves the
  credential email in place.
- [Alibaba](../packages/albedo_sdk/src/albedo_sdk/usage_feed/alibaba.gleam)
  reads the signed-in Bailian account with `bl usage token-plan`. Only the
  region and site vary. The
  [bounded command runner](../packages/albedo_ports/src/albedo_ports/subprocess.gleam)
  limits the environment to PATH, HOME, locale, timezone and proxy variables,
  stdout to 64 KiB and execution to 15 seconds. A selected proxy route prevents
  the command from running. A supplied
  [console session](../packages/albedo_sdk/src/albedo_sdk/usage_feed/console.gleam)
  provides the HTTP fallback when the command cannot supply windows.
- [Z.ai](../packages/albedo_sdk/src/albedo_sdk/usage_feed/zai.gleam) reads
  five-hour and weekly Coding Plan windows for credit and token plans. Monthly
  MCP requests have no fixed window length in seconds. The feed sends the raw
  API key in the authorization header. It uses the reported percentage first,
  then the spent or remaining amount against the allowance.

See [quota sources](quota.md#accounts) for profile discovery.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Quota](quota.md)
- [Model authentication](auth.md)
