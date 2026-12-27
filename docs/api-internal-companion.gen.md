# internal companion API reference

Generated from [OpenAPI](openapi.yaml) by
`go -C cli generate ./internal/daemon`. Audience grouping does not grant or
restrict access.

See [API workflows](http-api-workflows.md) for conditional edits and recovery.

## checkPairedBrowser

`GET /server/iroh/browsers/{signer_id}`

Recovery: `safe-read`.

## recordPairedBrowserConnection

`POST /server/iroh/browsers/{signer_id}/connected`

Recovery: `no-automatic-replay`.

## confirmIrohDelivery

`POST /server/iroh/delivered/{stream}`

Recovery: `no-automatic-replay`.

## registerIrohCompanion

`POST /server/iroh/ready`

Recovery: `no-automatic-replay`.

## redeemPairingInvitation

`POST /server/iroh/redeem`

Recovery: `no-automatic-replay`.

## getHistoryAttachment

`GET /sessions/{session_id}/history/{entry_id}/attachments/{index}`

Recovery: `safe-read`.
