# OpenAI (`albedo_ext_openai`)

`"openai"` ([`extension.gleam`](src/albedo_ext_openai/extension.gleam), on by
default) connects API-key profiles to OpenAI-compatible Responses and Chat
Completions endpoints.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"openai"`), `QuotaPlugin`

`pool` constructs profile-bound key-account clients over
[`albedo_openai`](../../packages/albedo_openai/README.md), and `QuotaPlugin`
reads profile usage without adding OAuth login. Explicit bindings (`accountId`
or `accountIds`), inline keys, and matching environment variables take
precedence. An unbound profile whose `baseUrl` names a custom endpoint (any
valid HTTP or HTTPS host other than `api.openai.com` and `chatgpt.com`) falls
back to an anonymous connection without an `Authorization` header so local or
tailnet OpenAI-compatible servers work without a dummy entry in `creds.json`.
Turn and title requests send `user-agent: albedo` and `session-id` (when the
session ID contains only letters, digits, `-`, `.`, and `_`) without adding
extra request-body fields.

`embed` posts to `/embeddings` below the same endpoint, with the same key and
headers. It names whether the texts are queries or documents as `input_type`,
except to `api.openai.com`, and sends the request again without it when the
server answers 400 or 422
([`embeddings.gleam`](src/albedo_ext_openai/embeddings.gleam)).

## Profile settings

In `config.json`, an `"openai"` profile accepts:

- `chat`: `false` for a server that only embeds. Adding an embedding server in
  either client saves it, and the profile stays out of `/model`.
- `imageEdge`: optional positive integer image edge cap (clamped to
  `albedo_model.max_image_edge`).
- `headers`: optional map of extra HTTP headers sent on each model request,
  shared with the [Anthropic API extension](../anthropic_api/README.md) through
  [`albedo_openai/headers`](../../packages/albedo_openai/src/albedo_openai/headers.gleam).
  Header names must be valid RFC 9110 tokens and may not reuse names Albedo sets
  (`authorization`, `content-type`, `accept`, `user-agent`, `session-id`,
  matched case-insensitively). Literal values must not contain CR or LF. Values
  may contain `{session_id}` and `{session_name}` placeholders (unknown
  placeholders are rejected at config load). Substitution runs on every request
  so `{session_name}` follows renames (`""` when the session is unnamed);
  non-printable and non-ASCII characters (including CR, LF, and control
  characters) are stripped from substituted values and any header left empty is
  omitted.
- `requestEncodings`: optional map from a base URL to `zstd` or `gzip`, shared
  with the [Anthropic API extension](../anthropic_api/README.md) through
  [`albedo_openai/request_coding`](../../packages/albedo_openai/src/albedo_openai/request_coding.gleam).
  Model requests to that exact base URL, trailing slashes aside, go out with
  that coding on either protocol. Each key account's own endpoint is looked up,
  which codes a rotation only for the bases listed. Token counts stay plain. A
  `content-encoding` in `headers` sends a plain body, and an entry replaces the
  coding a [known endpoint](../../robot-docs/provider-requests.md#transport)
  gets. Two keys naming one base, or another coding, refuse the profile. Set an
  entry only for a server you know decodes that coding. Albedo's own
  [proxy](../proxy/README.md) takes `gzip` and `zstd`.

For example, to tell a gateway which session each request belongs to:

```json
{
  "extension": "openai",
  "baseUrl": "https://gateway.example/v1",
  "protocol": "chat_completions",
  "model": "openai/gpt-5",
  "headers": {
    "x-gateway-session-id": "{session_id}",
    "x-gateway-tags": "albedo,{session_name}"
  }
}
```

See [authentication](../../robot-docs/auth.md) and
[provider requests](../../robot-docs/provider-requests.md#transport).
