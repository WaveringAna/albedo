# albedo_gemini

`albedo_gemini` encodes model requests and reduces Google generateContent
streams. Provider extensions choose the URL, authentication, and headers, while
these modules handle encoding, streaming, and error translation:

- [`albedo_gemini/request`](src/albedo_gemini/request.gleam) encodes requests
  and exposes `count_fields` for token-count requests.
- [`albedo_gemini/stream`](src/albedo_gemini/stream.gleam) exports `reducer`.
- [`albedo_gemini/refusal`](src/albedo_gemini/refusal.gleam) converts Google
  errors into typed model errors.

## Generate the wire codecs

Edit [gemini.openapi.yaml](gemini.openapi.yaml) and run
`packages/albedo_gemini/generate.sh` from the repository root in `nix develop`.
Commit the [generated sources](src/albedo_gemini/generated) with the schema. Add
`--check` to compare without writing.

The schema preserves request field order. `CountFields` gives routes the ordered
prompt fields for their own count wrappers. Replay keeps portable text and
calls, with a placeholder signature on each call. The reducer reads simple text
frames directly and uses the generated decoders for other frames. It checks
errors first and validates every candidate before publishing the first.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
