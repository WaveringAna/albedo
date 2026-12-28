# Google Vertex AI (`albedo_ext_vertex`)

`"vertex"` ([`extension.gleam`](src/albedo_ext_vertex/extension.gleam), on by
default) connects Gemini profiles to Google Vertex AI using Application Default
Credentials. It handles Gemini models only (Claude models use
[`claude`](../claude/README.md) or [`bedrock`](../bedrock/README.md)).

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelProviderPlugin` (`"google-vertex"`)

The resolver builds Vertex Gemini requests using the profile's project and
location settings and acquires ADC tokens for upstream calls. Token requests
report transport failures separately from HTTP error responses.

See [authentication](../../robot-docs/auth.md).
