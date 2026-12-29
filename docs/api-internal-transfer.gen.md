# internal transfer API reference

Generated from [OpenAPI](openapi.yaml) by
`go -C cli generate ./internal/daemon`. Audience grouping does not grant or
restrict access.

See [API workflows](http-api-workflows.md) for conditional edits and recovery.

## findLocalAgents

`POST /extensions/agents/sessions`

Recovery: `safe-read`.

## admitForwardedMail

`POST /mail/forwarded`

Recovery: `no-automatic-replay`.

## collectForwardedMail

`POST /mail/forwarded/collect`

Recovery: `no-automatic-replay`.

## postMeshCheckpoint

`POST /server/mesh/checkpoints/{transfer_id}`

Recovery: `no-automatic-replay`.

## checkTransferShape

`POST /transfers/check`

Recovery: `no-automatic-replay`.

## getTransferPreflight

`GET /transfers/preflight`

Recovery: `safe-read`.

## getTransferProtocol

`GET /transfers/protocol`

Recovery: `safe-read`.

## getTransfer

`GET /transfers/{transfer_id}`

Recovery: `safe-read`.

## finishTransfer

`POST /transfers/{transfer_id}/finish`

Recovery: `no-automatic-replay`.

## getTransferImport

`GET /transfers/{transfer_id}/import`

Recovery: `safe-read`.

## stageTransfer

`PUT /transfers/{transfer_id}/import`

Recovery: `no-automatic-replay`.

## activateTransfer

`POST /transfers/{transfer_id}/import/activate`

Recovery: `no-automatic-replay`.

## recordTransferOccurrences

`POST /transfers/{transfer_id}/import/occurrences`

Recovery: `no-automatic-replay`.

## putTransferSegment

`PUT /transfers/{transfer_id}/import/segments/{index}`

Recovery: `no-automatic-replay`.
