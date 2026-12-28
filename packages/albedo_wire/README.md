# albedo_wire

[gleam-openapi](https://tangled.org/albedo.sh/gleam-openapi) generates this
package's Gleam sources from [Albedo's contract](../../docs/openapi.yaml) at
build time. The daemon, [SDK](../albedo_sdk/gleam.toml) and
[extension services](../../robot-docs/plugins.md#http-services) import the
generated modules. Rust builds the generator. The generated package runs with
the Gleam dependencies in [gleam.toml](gleam.toml).

## Generate and check

Generated OpenAPI sources are untracked and built on demand by
[`scripts/codegen.sh`](../../scripts/codegen.sh) (invoked automatically by
`nix develop`, `albedo-build`, `test/quick.sh`, and `test.sh`) and by Nix
derivations in [`nix/packages/codegen.nix`](../../nix/packages/codegen.nix).
After editing the contract, run:

```sh
nix develop
scripts/codegen.sh --all --force
go -C cli/tools/apigen run . -only docs
test/quick.sh api-generated web-generated
test/packages.sh test albedo_wire
./test.sh contracts
```

For Gleam alone, run `packages/albedo_wire/generate.sh`.
[The script](generate.sh) generates server-mode codecs (`--mode server`), omits
per-operation HTTP wrappers (`--omit-operation-helpers`), omits unused checked
encoders, response catalog entries, inline parameter models, and runtime modules
(`--omit-checked-encoders`, `--omit-response-catalog`,
`--slim-server-operations`, `--omit-unused-runtime`,
`--unreferenced-codec encode`, `--omit-parameter-models`), and emits typed query
and header decoders in `src/albedo_wire_params.gleam`. Stored responses, patch
re-encoders, and outbound daemon-to-daemon relay operations opt into extra codec
directions and response metadata via `x-gleam-codec`,
`x-gleam-checked-encode: true`, and `x-gleam-client: true` in
`docs/openapi.yaml`.

The generator owns all of `src/` (gitignored), including the validation runtime
and HTTP helpers. `--sources-only` leaves the workspace manifest and tests here
under Albedo's control. Edit the contract or generator rather than editing
generated files. The [lint profiles](../../robot-docs/gleam-lint.md) exclude
generated sources and still check this package's tests.

## Route and send requests

Pass the HTTP method and the server's path segments to `router.route` (in
generated `src/albedo_wire_router.gleam`). Match the returned constructor to get
the captured path fields. Keep decoding with the field's owner so an encoded
slash stays in one segment. The router selects a path before checking its
method. Handle `MethodNotAllowed(methods)` with a 405 and an `Allow` header
after admission. Keep missing routes distinct from unsupported methods.

The [daemon](../../apps/albedo/src/albedo/lifecycle/server.gleam) reuses that
match for its body limit and handler. Pairing has its own authorization rules.
The daemon looks up extension services in the registry first. A service can use
the same router for its documented paths, as the
[proxy](../../extensions/proxy/src/albedo_ext_proxy/extension.gleam) does.

The
[proxy upload handler](../../extensions/proxy/src/albedo_ext_proxy/files.gleam)
passes `albedo_bytes.split_once` to `media.parse_multipart_with` (in generated
`src/albedo_wire_media.gleam`). The generated code validates boundaries and
headers while the application searches binary files with the Erlang runtime.

For an outbound call, select its constant from the generated
`src/albedo_wire_operations.gleam` catalog and pass raw arguments to
`http.request` (in generated `src/albedo_wire_http.gleam`). It encodes the path
and query and checks the body against the operation. The
[transfer relay](../../apps/albedo/src/albedo/records/transfer/relays.gleam)
sends the relative URL and body over SSH. The target supplies its own daemon
token. Keep protocol negotiation ahead of response decoding so older peers still
receive the right upgrade advice.

## Use a codec

- Look in the operation tag's module for its models. Shared types live in
  generated `src/albedo_wire/common.gleam`. The generated
  `src/albedo_wire/unreferenced.gleam` module includes session and collection
  events. `src/albedo_wire_http.gleam` looks up operations by ID or JSON Pointer
  and provides transport-independent request and response helpers.
- Choose `model_page_decoder()` to read a `ModelPage`, `encode_model_page` to
  write one, or `checked_encode_model_page` when the caller must reject output
  that violates the schema (see generated `src/albedo_wire/models.gleam`). For a
  closed JSON request, pass its generated decoder to
  [`schema_body`](../albedo_sdk/src/albedo_sdk/http_api.gleam). That helper
  checks the media type, duplicate keys and trailing input before decoding.
- Keep the distinction between missing and null. For a required nullable
  property, `None` writes null. For an optional nullable property, `None` omits
  it, `Some(None)` writes null and `Some(Some(value))` writes the value. For a
  merge-patch field typed as `Patch(a)` (in generated `src/albedo_wire.gleam`),
  use `Keep`, `Clear` or `Set(value)`. Check the generated field type because an
  alias can itself be nullable.
- Build the generated record for an object and the matching constructor for a
  tagged union. The encoder supplies constant discriminators. A flattened
  `allOf` combines properties in one record. Maps use `Dict`, arrays use lists,
  and a fixed prefix and rest can form a tuple. Open objects preserve additional
  fields in `extra_properties`. Use `dict.new()` for none.
- For a stream event, derive the event name from the payload's constructor. The
  [proxy](../../extensions/proxy/src/albedo_ext_proxy/extension.gleam) pairs
  `get_proxy_event_tag` with `encode_proxy_event` for Responses and
  `get_proxy_message_event_tag` with `encode_proxy_message_event` for Messages.
  Both use the same `type` value for the SSE name and JSON data.
- Use `x-gleam-encoded-json: true` for a value the application already encodes,
  such as a
  [replay event](../../apps/albedo/src/albedo/http/sessions/http_session_stream.gleam).
  The field accepts `json.Json` directly. For an optional field, `None` omits it
  and `Some(json.null())` writes null. The schema still governs validation.
- Keep tool arguments and extension data as `DynamicJSON` only where the schema
  permits arbitrary JSON. Prefer typed records for their envelopes. A general
  schema can have a dynamic representation even when its decoder enforces
  constraints.

## Check the boundary

Generated decoders check the schema and distinguish requests from responses.
They check properties, alternatives, patterns and bounds. `maxLength` counts
Unicode scalars. A generated text decoder with `x-max-utf8-bytes` also checks
the UTF-8 byte count. Keep route-specific rules, `x-albedo-validation`, total
encoded response budgets and admission checks with the owning handler. Ordinary
encoders do not truncate values or check every constraint. Bound text before
constructing the record and measure the encoded size for paged output.

[Package properties](test/albedo_wire_test.gleam) check merge patches, prompt
limits, pending inputs and historical creation receipts. Keep the input schemas
separate from the stored intents. For example, an old child with a blank name
must still load even though a new child needs a name.
[Cross-language contracts](../../robot-docs/testing.md#cross-language-contracts)
check generated events with an independent Go validator. Go end-to-end tests use
the same validator on live responses.

## Update the generator

Pin a published commit in [flake.nix](../../flake.nix), run `nix flake lock` and
inspect the [lock change](../../flake.lock). Build
`nix build --no-link .#gleam-openapi`, enter a fresh development shell and
repeat the generation and checks above. Compare upstream's runtime requirements
with [gleam.toml](gleam.toml) and follow the
[workspace dependency rules](../../robot-docs/workspace-packages.md) for any
changes. Preserve the upstream MIT notice on generated runtime code.
