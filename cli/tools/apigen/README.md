# API generator

`apigen` generates the Go daemon protocol client, operation metadata and the API
digest shared by the CLI, daemon and web client from
[`docs/openapi.yaml`](../../../docs/openapi.yaml).

## Generate and check

In `nix develop`, run `go -C cli generate ./internal/daemon` from the repository
root. [The generation directive](../../internal/daemon/connection.go) invokes
`apigen`. It runs
[the pinned Gleam generator](../../../packages/albedo_wire/README.md) on the
original contract before writing the Go client and shared digest. Run
`npm --prefix web run generate` to update the web client.

Use `test/quick.sh api-generated web-generated` to check all three outputs. The
first check runs `go -C cli/tools/apigen run . -check` to report stale output
and obsolete Go or Gleam files without rewriting them.

## Outputs and modules

The generator writes these outputs and uses these modules:

- [`split.go`](split.go) groups Go client declarations by the operations that
  use them. Shared declarations go in `cli/internal/daemon/protocol/api.gen.go`
  and domain-specific types and builders go in `api_*.gen.go` beside it.
  Generation removes obsolete domain files.
- `cli/internal/daemon/protocol/digest.gen.go` receives the protocol digest.
- `apps/albedo/src/albedo/http/api_digest.gleam` receives the daemon API digest.
  The web client reads the same digest from `web/src/lib/api-digest.gen.ts`.
- [`patches.go`](patches.go) emits patch-only presence fields and containing
  serializers in `patches.gen.go`, while response fields keep their ordinary
  types.
- [`metadata.go`](metadata.go) emits open problem constants, operation recovery
  helpers, and audience reference pages from the canonical operation metadata.
  Audience grouping does not change authorization.

## Client generation rules

An operation marked `x-albedo-go-client: false` has no Go request builder or
client method. Use that marker on operations that only the pairing process or
the web client calls. The marker does not change the API digest, the reference
pages, or the recovery table.

[`requests.tmpl`](requests.tmpl) emits one `New<Operation>Request` for each
operation. It takes the path arguments and the parameter struct, and returns a
`RequestBuilder` that the daemon adapter calls with the server address and the
encoded body. The builder reads the parameter struct on each call, so paging
changes the cursor in place and calls the same builder again. It sets the
content type itself when the operation accepts exactly one that is not
multipart. Otherwise the caller passes the content type as the last argument.

The generator adapts schemas for Go code generation, while the daemon adapter
owns response decoding and event socket framing.

See [the testing reference](../../../robot-docs/testing.md) and
[Change the HTTP API](../../../docs/contributing-api.md) for the contract
workflow.
