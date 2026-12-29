# client API reference

Generated from [OpenAPI](openapi.yaml) by
`go -C cli generate ./internal/daemon`. Audience grouping does not grant or
restrict access.

See [API workflows](http-api-workflows.md) for conditional edits and recovery.

## getAgentEnquiry

`GET /agent-enquiries/{profile}`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `enquiry_not_found`

## beginAgentEnquiry

`PUT /agent-enquiries/{profile}`

Recovery: `no-automatic-replay`.

Documented HTTP problem codes:

- `profile_not_found`
- `not_an_agent_profile`
- `too_many_enquiries`

## cancelAgentEnquiry

`DELETE /agent-enquiries/{profile}`

Recovery: `no-automatic-replay`.

## getAuth

`GET /auth`

Recovery: `safe-read`.

## patchAccount

`PATCH /auth/accounts/{account_id}`

Recovery: `refresh-before-edit`.

## deleteAccount

`DELETE /auth/accounts/{account_id}`

Recovery: `no-automatic-replay`.

## clearAccountLimit

`DELETE /auth/accounts/{account_id}/limit`

Recovery: `repeat-identical-intent`.

## putKeyAccount

`PUT /auth/keys/{account_id}`

Recovery: `no-automatic-replay`.

## getLogin

`GET /auth/logins/{login_id}`

Recovery: `safe-read`.

## createLogin

`PUT /auth/logins/{login_id}`

Recovery: `no-automatic-replay`.

## answerLogin

`PATCH /auth/logins/{login_id}`

Recovery: `refresh-before-edit`.

## cancelLogin

`DELETE /auth/logins/{login_id}`

Recovery: `no-automatic-replay`.

## getEvents

`GET /events`

Recovery: `safe-read`.

## listBrowserSessions

`GET /extensions/browser/sessions`

Recovery: `safe-read`.

## listBrowserViews

`GET /extensions/browser/sessions/{session_id}`

Recovery: `safe-read`.

## openBrowserView

`GET /extensions/browser/view/{session_id}/{browser_id}`

Recovery: `safe-read`.

## listHosts

`GET /hosts`

Recovery: `safe-read`.

## probeHost

`POST /hosts/{host}/probe`

Recovery: `no-automatic-replay`.

## listModels

`GET /models`

Recovery: `safe-read`.

## getServer

`GET /server`

Recovery: `safe-read`.

## configurePairing

`PATCH /server/iroh`

Recovery: `no-automatic-replay`.

Documented HTTP problem codes:

- `invalid_request`
- `iroh_move_required`
- `iroh_relay_refused`
- `iroh_unavailable`
- `precondition_failed`
- `precondition_required`

## disablePairing

`DELETE /server/iroh`

Recovery: `no-automatic-replay`.

## listPairedBrowsers

`GET /server/iroh/browsers`

Recovery: `safe-read`.

## renamePairedBrowser

`PATCH /server/iroh/browsers/{signer_id}`

Recovery: `no-automatic-replay`.

## revokePairedBrowser

`DELETE /server/iroh/browsers/{signer_id}`

Recovery: `no-automatic-replay`.

## createPairingInvitation

`POST /server/iroh/invitations`

Recovery: `no-automatic-replay`.

## preparePairingRelayMove

`POST /server/iroh/moves`

Recovery: `no-automatic-replay`.

Documented HTTP problem codes:

- `invalid_request`
- `iroh_move_pending`
- `iroh_relay_refused`
- `iroh_relay_unreachable`
- `iroh_unavailable`
- `precondition_failed`
- `precondition_required`

## confirmPairingRelayMove

`POST /server/iroh/moves/{move}`

Recovery: `no-automatic-replay`.

Documented HTTP problem codes:

- `invalid_request`
- `iroh_move_not_found`
- `iroh_move_unproven`

## getMeshBoards

`GET /server/mesh/boards`

Recovery: `safe-read`.

## getMeshBoard

`GET /server/mesh/boards/{board_id}`

Recovery: `safe-read`.

## putMeshBoard

`PUT /server/mesh/boards/{board_id}`

Recovery: `no-automatic-replay`.

Documented HTTP problem codes:

- `mesh_board_conflict`

## postMeshHandoff

`POST /server/mesh/handoff`

Recovery: `no-automatic-replay`.

## getMeshMachines

`GET /server/mesh/machines`

Recovery: `safe-read`.

## getMeshMembership

`GET /server/mesh/membership`

Recovery: `safe-read`.

## postMeshAccept

`POST /server/mesh/membership/accept`

Recovery: `no-automatic-replay`.

## postMeshInvitation

`POST /server/mesh/membership/invitations`

Recovery: `no-automatic-replay`.

## postMeshJoin

`POST /server/mesh/membership/join`

Recovery: `no-automatic-replay`.

## deleteMeshMachine

`DELETE /server/mesh/membership/machines/{machine_id}`

Recovery: `no-automatic-replay`.

## getMeshReplicas

`GET /server/mesh/replicas`

Recovery: `safe-read`.

## getMeshReplica

`GET /server/mesh/replicas/{owner}/{session}`

Recovery: `safe-read`.

## putMeshReplication

`PUT /server/mesh/replication/{session}`

Recovery: `no-automatic-replay`.

## shutdownServer

`POST /server/shutdown`

Recovery: `no-automatic-replay`.

## listSessions

`GET /sessions`

Recovery: `safe-read`.

## getSession

`GET /sessions/{session_id}`

Recovery: `safe-read`.

## createSession

`PUT /sessions/{session_id}`

Recovery: `repeat-identical-intent`.

ACP sessions: any client.

## deleteSession

`DELETE /sessions/{session_id}`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## attachACPSession

`PUT /sessions/{session_id}/acp-attachment`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## releaseACPSession

`DELETE /sessions/{session_id}/acp-attachment`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## renewACPSession

`POST /sessions/{session_id}/acp-attachment/renew`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## signOutACPMCPServer

`DELETE /sessions/{session_id}/acp-mcp-servers/{name}/sign-in`

Recovery: `repeat-identical-intent`.

ACP sessions: any client.

## startACPMCPSignIn

`PUT /sessions/{session_id}/acp-mcp-sign-ins/{login_id}`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## getACPPlan

`GET /sessions/{session_id}/acp-plan`

Recovery: `safe-read`.

## getActiveOutputContent

`GET /sessions/{session_id}/active-output/{content_id}`

Recovery: `safe-read`.

## getCatalog

`GET /sessions/{session_id}/catalog`

Recovery: `safe-read`.

## getSessionChanges

`GET /sessions/{session_id}/changes`

Recovery: `safe-read`.

## getCompaction

`GET /sessions/{session_id}/compactions/{action_id}`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `acp_owned`
- `attachment_lost`
- `identity_expired`
- `identity_invalid`
- `compaction_unknown`
- `request_unavailable`

## putCompaction

`PUT /sessions/{session_id}/compactions/{action_id}`

Recovery: `repeat-identical-intent`.

ACP sessions: only the editor that holds the attachment.

Documented HTTP problem codes:

- `invalid_request`
- `acp_owned`
- `attachment_lost`
- `identity_invalid`
- `id_conflict`
- `identity_expired`
- `session_busy`
- `session_not_found`
- `request_unavailable`

## getSessionConfiguration

`GET /sessions/{session_id}/configuration`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `session_not_found`
- `request_unavailable`

## patchSession

`PATCH /sessions/{session_id}/configuration`

Recovery: `refresh-before-edit`.

ACP sessions: only the editor that holds the attachment.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`
- `configuration_changed`
- `catalog_changed`
- `session_busy`
- `session_not_found`
- `request_unavailable`

## getContext

`GET /sessions/{session_id}/context`

Recovery: `safe-read`.

## getContextSection

`GET /sessions/{session_id}/context/{snapshot_id}/sections/{section_id}`

Recovery: `safe-read`.

## patchFastMode

`PATCH /sessions/{session_id}/fast-mode`

Recovery: `refresh-before-edit`.

ACP sessions: only the editor that holds the attachment.

## getSessionFile

`GET /sessions/{session_id}/files`

Recovery: `safe-read`.

## getHistory

`GET /sessions/{session_id}/history`

Recovery: `safe-read`.

## getHistoryContentBatch

`GET /sessions/{session_id}/history/content`

Recovery: `safe-read`.

## getHistoryImage

`GET /sessions/{session_id}/history/{entry_id}/{field}`

Recovery: `safe-read`.

## getInput

`GET /sessions/{session_id}/inputs/{input_id}`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `input_unknown`
- `input_conflict`
- `request_unavailable`

## putInput

`PUT /sessions/{session_id}/inputs/{input_id}`

Recovery: `repeat-identical-intent`.

ACP sessions: only the editor that holds the attachment.

Documented HTTP problem codes:

- `invalid_request`
- `identity_invalid`
- `id_conflict`
- `input_conflict`
- `observed_answer_changed`
- `identity_expired`
- `session_busy`
- `session_not_found`
- `request_unavailable`

## cancelInput

`POST /sessions/{session_id}/inputs/{input_id}/cancel`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## editInput

`POST /sessions/{session_id}/inputs/{input_id}/edit`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## holdInput

`POST /sessions/{session_id}/inputs/{input_id}/hold`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## releaseInput

`DELETE /sessions/{session_id}/inputs/{input_id}/hold`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## interruptSession

`POST /sessions/{session_id}/interrupt`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## restartKernel

`POST /sessions/{session_id}/kernel/restart`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

Documented HTTP problem codes:

- `invalid_request`
- `session_not_found`
- `request_unavailable`

## upgradeKernel

`POST /sessions/{session_id}/kernel/upgrade`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

Documented HTTP problem codes:

- `invalid_request`
- `session_not_found`
- `request_unavailable`

## getSessionMedia

`GET /sessions/{session_id}/media`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `shake_refused`
- `session_not_found`
- `request_unavailable`

## shakeSessionMedia

`POST /sessions/{session_id}/media/shake`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

Documented HTTP problem codes:

- `invalid_request`
- `shake_refused`
- `session_not_found`
- `request_unavailable`

## moveSessionToDaemon

`POST /sessions/{session_id}/move`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

## reloadSession

`POST /sessions/{session_id}/reload`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

Documented HTTP problem codes:

- `invalid_request`
- `session_not_found`
- `request_unavailable`

## getSessionRequests

`GET /sessions/{session_id}/requests`

Recovery: `safe-read`.

## rewindSession

`POST /sessions/{session_id}/rewind`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

## getShellCommand

`GET /sessions/{session_id}/shell-commands/{command_id}`

Recovery: `safe-read`.

## putShellCommand

`PUT /sessions/{session_id}/shell-commands/{command_id}`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

## getShellCommandOutput

`GET /sessions/{session_id}/shell-commands/{command_id}/output`

Recovery: `safe-read`.

## stopShellCommand

`POST /sessions/{session_id}/shell-commands/{command_id}/stop`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## putSideQuestion

`PUT /sessions/{session_id}/side-questions/{question_id}`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

## patchSideQuestion

`PATCH /sessions/{session_id}/side-questions/{question_id}`

Recovery: `refresh-before-edit`.

ACP sessions: only the editor that holds the attachment.

## cancelSideQuestion

`POST /sessions/{session_id}/side-questions/{question_id}/cancel`

Recovery: `no-automatic-replay`.

ACP sessions: only the editor that holds the attachment.

## getSessionStatus

`GET /sessions/{session_id}/status`

Recovery: `safe-read`.

## getSessionTier

`GET /sessions/{session_id}/tier`

Recovery: `safe-read`.

## generateSessionTitle

`POST /sessions/{session_id}/title-generation`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## putUpload

`PUT /sessions/{session_id}/uploads/{upload_id}`

Recovery: `repeat-identical-intent`.

ACP sessions: only the editor that holds the attachment.

Documented HTTP problem codes:

- `invalid_request`
- `identity_invalid`
- `identity_expired`
- `id_conflict`
- `image_invalid`
- `unsupported_media_type`
- `uploads_full`
- `session_not_found`
- `request_unavailable`

## recordVisit

`PUT /sessions/{session_id}/visits/{visit_id}`

Recovery: `no-automatic-replay`.

ACP sessions: any client.

## getSettings

`GET /settings`

Recovery: `safe-read`.

## getCapabilitySettings

`GET /settings/capabilities`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`

## patchCapabilitySettings

`PATCH /settings/capabilities`

Recovery: `refresh-before-edit`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`

## getDeclaredSettings

`GET /settings/extension_settings`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`

## patchDeclaredSettings

`PATCH /settings/extension_settings`

Recovery: `refresh-before-edit`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`

## getExtensionSettings

`GET /settings/extensions`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`

## patchExtensionSettings

`PATCH /settings/extensions`

Recovery: `refresh-before-edit`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`

## getMCPSettings

`GET /settings/mcp`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`

## patchMCPSettings

`PATCH /settings/mcp`

Recovery: `refresh-before-edit`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`
- `mcp_server_unstartable`
- `mcp_server_unreachable`
- `mcp_server_timeout`
- `mcp_server_refused`
- `mcp_server_malformed`
- `mcp_server_incompatible`

## getModelSettings

`GET /settings/models`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`

## patchModelSettings

`PATCH /settings/models`

Recovery: `refresh-before-edit`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`

## getProviderSettings

`GET /settings/providers`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`

## patchProviderSettings

`PATCH /settings/providers`

Recovery: `refresh-before-edit`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`

## getUISettings

`GET /settings/ui`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`

## patchUISettings

`PATCH /settings/ui`

Recovery: `refresh-before-edit`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`

## getStats

`GET /stats`

Recovery: `safe-read`.

## getStorage

`GET /storage`

Recovery: `safe-read`.

## attachTerminal

`GET /terminals/{terminal_id}`

Recovery: `safe-read`.

## closeTerminal

`DELETE /terminals/{terminal_id}`

Recovery: `no-automatic-replay`.

## getUsage

`GET /usage`

Recovery: `safe-read`.

## getQuota

`GET /usage/quota`

Recovery: `safe-read`.

## getQuotaHistory

`GET /usage/quota/history`

Recovery: `safe-read`.

## getWorkspaces

`GET /workspaces`

Recovery: `safe-read`.

## getWrapped

`GET /wrapped`

Recovery: `safe-read`.

## markWrappedSeen

`PUT /wrapped/{year}/seen`

Recovery: `repeat-identical-intent`.

## clearWrappedSeen

`DELETE /wrapped/{year}/seen`

Recovery: `repeat-identical-intent`.
