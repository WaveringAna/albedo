# extension API reference

Generated from [OpenAPI](openapi.yaml) by
`go -C cli generate ./internal/daemon`. Audience grouping does not grant or
restrict access.

See [API workflows](http-api-workflows.md) for conditional edits and recovery.

## runMovedAgentCall

`POST /extensions/agents/sessions/{session_id}/{op}`

Recovery: `no-automatic-replay`.

## reportArtifactError

`POST /extensions/artifacts/frame/{frame}/{version}/.albedo/errors`

Recovery: `no-automatic-replay`.

## getArtifactFileByName

`GET /extensions/artifacts/frame/{frame}/{version}/.albedo/file`

Recovery: `safe-read`.

## saveArtifactState

`POST /extensions/artifacts/frame/{frame}/{version}/.albedo/state`

Recovery: `no-automatic-replay`.

## getArtifactLatestVersion

`GET /extensions/artifacts/frame/{frame}/{version}/.albedo/version`

Recovery: `safe-read`.

## getArtifactFile

`GET /extensions/artifacts/frame/{frame}/{version}/{path}`

Recovery: `safe-read`.

## listArtifacts

`GET /extensions/artifacts/items`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `continuation_expired`
- `invalid_continuation`

## getArtifact

`GET /extensions/artifacts/items/{artifact_id}`

Recovery: `safe-read`.

## deleteArtifact

`DELETE /extensions/artifacts/items/{artifact_id}`

Recovery: `no-automatic-replay`.

## listAttentionProviders

`GET /extensions/ask/attention`

Recovery: `safe-read`.

## changeAttentionProvider

`POST /extensions/ask/attention/{name}`

Recovery: `no-automatic-replay`.

## listEmbeddingProviders

`GET /extensions/ask/embeddings`

Recovery: `safe-read`.

## chooseEmbeddings

`POST /extensions/ask/embeddings/{name}`

Recovery: `no-automatic-replay`.

## listDiscordBots

`GET /extensions/discord/bots`

Recovery: `safe-read`.

## createDiscordBot

`POST /extensions/discord/bots`

Recovery: `no-automatic-replay`.

## getDiscordBot

`GET /extensions/discord/bots/{bot_id}`

Recovery: `safe-read`.

## patchDiscordBot

`PATCH /extensions/discord/bots/{bot_id}`

Recovery: `refresh-before-edit`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`

## deleteDiscordBot

`DELETE /extensions/discord/bots/{bot_id}`

Recovery: `no-automatic-replay`.

Documented HTTP problem codes:

- `invalid_request`
- `precondition_required`
- `precondition_failed`

## putDiscordChannel

`PUT /extensions/discord/bots/{bot_id}/channels/{channel_id}`

Recovery: `no-automatic-replay`.

## getDiscordDMs

`GET /extensions/discord/bots/{bot_id}/dms`

Recovery: `safe-read`.

## putDiscordDM

`PUT /extensions/discord/bots/{bot_id}/dms/{user_id}`

Recovery: `no-automatic-replay`.

## deleteDiscordDM

`DELETE /extensions/discord/bots/{bot_id}/dms/{user_id}`

Recovery: `no-automatic-replay`.

## listDiscordGuilds

`GET /extensions/discord/bots/{bot_id}/guilds`

Recovery: `safe-read`.

## deleteDiscordRequest

`DELETE /extensions/discord/bots/{bot_id}/requests/{user_id}`

Recovery: `no-automatic-replay`.

## getExport

`GET /extensions/export/exports/{export_id}`

Recovery: `safe-read`.

## deleteExport

`DELETE /extensions/export/exports/{export_id}`

Recovery: `no-automatic-replay`.

## approveExport

`POST /extensions/export/exports/{export_id}/approve`

Recovery: `refresh-before-edit`.

## downloadExport

`GET /extensions/export/exports/{export_id}/archive`

Recovery: `safe-read`.

## cancelExport

`POST /extensions/export/exports/{export_id}/cancel`

Recovery: `no-automatic-replay`.

## listExportFindings

`GET /extensions/export/exports/{export_id}/findings`

Recovery: `safe-read`.

## previewExport

`GET /extensions/export/exports/{export_id}/preview`

Recovery: `safe-read`.

## getExportModel

`GET /extensions/export/model`

Recovery: `safe-read`.

## deleteExportModel

`DELETE /extensions/export/model`

Recovery: `no-automatic-replay`.

## listExports

`GET /extensions/export/sessions/{session_id}/exports`

Recovery: `safe-read`.

## createExport

`POST /extensions/export/sessions/{session_id}/exports`

Recovery: `repeat-identical-intent`.

## readHonchoSession

`GET /extensions/honcho/sessions/{session_id}`

Recovery: `safe-read`.

## changeHonchoSession

`POST /extensions/honcho/sessions/{session_id}`

Recovery: `no-automatic-replay`.

## getLinkGroup

`GET /extensions/links/groups`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `continuation_expired`
- `invalid_continuation`
- `link_migration_conflict`

## mergeLinkGroups

`POST /extensions/links/groups`

Recovery: `no-automatic-replay`.

## unlinkWorkspace

`DELETE /extensions/links/groups`

Recovery: `no-automatic-replay`.

## readQueue

`GET /extensions/mail/sessions/{session_id}/queue`

Recovery: `safe-read`.

## clearQueue

`DELETE /extensions/mail/sessions/{session_id}/queue`

Recovery: `no-automatic-replay`.

## arrangeQueue

`PUT /extensions/mail/sessions/{session_id}/queue/order`

Recovery: `no-automatic-replay`.

## dropQueued

`DELETE /extensions/mail/sessions/{session_id}/queue/{item_id}`

Recovery: `no-automatic-replay`.

## moveQueuedFirst

`POST /extensions/mail/sessions/{session_id}/queue/{item_id}/first`

Recovery: `no-automatic-replay`.

## listPaperclips

`GET /extensions/paperclips/items`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `continuation_expired`
- `invalid_continuation`

## createPaperclips

`POST /extensions/paperclips/items`

Recovery: `no-automatic-replay`.

## getPaperclips

`GET /extensions/paperclips/items/{item_id}`

Recovery: `safe-read`.

## patchPaperclips

`PATCH /extensions/paperclips/items/{item_id}`

Recovery: `refresh-before-edit`.

## deletePaperclips

`DELETE /extensions/paperclips/items/{item_id}`

Recovery: `no-automatic-replay`.

## importPersona

`POST /extensions/personas/import`

Recovery: `no-automatic-replay`.

## listPersonas

`GET /extensions/personas/items`

Recovery: `safe-read`.

## getPersona

`GET /extensions/personas/items/{persona_id}`

Recovery: `safe-read`.

## savePersona

`PUT /extensions/personas/items/{persona_id}`

Recovery: `refresh-before-edit`.

## deletePersona

`DELETE /extensions/personas/items/{persona_id}`

Recovery: `refresh-before-edit`.

## exportPersona

`GET /extensions/personas/items/{persona_id}/export`

Recovery: `safe-read`.

## previewPersona

`POST /extensions/personas/items/{persona_id}/preview`

Recovery: `safe-read`.

## reloadPersonas

`POST /extensions/personas/reload`

Recovery: `no-automatic-replay`.

## getPhotonStatus

`GET /extensions/photon/status`

Recovery: `safe-read`.

## upgradeProxyAcp

`GET /extensions/proxy/v1/acp`

Recovery: `safe-read`.

## createProxyCompletion

`POST /extensions/proxy/v1/chat/completions`

Recovery: `no-automatic-replay`.

## listProxyFiles

`GET /extensions/proxy/v1/files`

Recovery: `safe-read`.

## uploadProxyFile

`POST /extensions/proxy/v1/files`

Recovery: `no-automatic-replay`.

## getProxyFile

`GET /extensions/proxy/v1/files/{id}`

Recovery: `safe-read`.

## deleteProxyFile

`DELETE /extensions/proxy/v1/files/{id}`

Recovery: `repeat-identical-intent`.

## createProxyMessage

`POST /extensions/proxy/v1/messages`

Recovery: `no-automatic-replay`.

## listProxyModels

`GET /extensions/proxy/v1/models`

Recovery: `safe-read`.

## getProxyModel

`GET /extensions/proxy/v1/models/{id}`

Recovery: `safe-read`.

## createProxyResponse

`POST /extensions/proxy/v1/responses`

Recovery: `no-automatic-replay`.

## listSessionQuestions

`GET /extensions/questions/sessions/{session_id}`

Recovery: `safe-read`.

## getQuestionSet

`GET /extensions/questions/sets/{set_id}`

Recovery: `safe-read`.

## answerQuestionSet

`POST /extensions/questions/sets/{set_id}/answer`

Recovery: `no-automatic-replay`.

## dismissQuestionSet

`POST /extensions/questions/sets/{set_id}/dismiss`

Recovery: `no-automatic-replay`.

## replyToSuggestion

`POST /extensions/questions/sets/{set_id}/reply`

Recovery: `no-automatic-replay`.

## startSuggestion

`POST /extensions/questions/sets/{set_id}/start`

Recovery: `no-automatic-replay`.

## listJobs

`GET /extensions/run/sessions/{session_id}/jobs`

Recovery: `safe-read`.

## listRecentJobs

`GET /extensions/run/sessions/{session_id}/jobs/recent`

Recovery: `safe-read`.

## readJobOutput

`GET /extensions/run/sessions/{session_id}/jobs/{job_id}/output`

Recovery: `safe-read`.

## stopJob

`POST /extensions/run/sessions/{session_id}/jobs/{job_id}/stop`

Recovery: `no-automatic-replay`.

## listSchedule

`GET /extensions/schedule/jobs`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `continuation_expired`
- `invalid_continuation`

## createSchedule

`POST /extensions/schedule/jobs`

Recovery: `no-automatic-replay`.

## getSchedule

`GET /extensions/schedule/jobs/{job_id}`

Recovery: `safe-read`.

## patchSchedule

`PATCH /extensions/schedule/jobs/{job_id}`

Recovery: `refresh-before-edit`.

## deleteSchedule

`DELETE /extensions/schedule/jobs/{job_id}`

Recovery: `no-automatic-replay`.

## listSkillLoads

`GET /extensions/skills/loads`

Recovery: `safe-read`.

## listWebSearchProviders

`GET /extensions/web-search/providers`

Recovery: `safe-read`.

## changeWebSearchProvider

`POST /extensions/web-search/providers/{name}`

Recovery: `no-automatic-replay`.

## getDelivery

`GET /extensions/webhooks/deliveries/{delivery_id}`

Recovery: `safe-read`.

## listHooks

`GET /extensions/webhooks/hooks`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `continuation_expired`
- `invalid_continuation`

## createHook

`POST /extensions/webhooks/hooks`

Recovery: `no-automatic-replay`.

## getHook

`GET /extensions/webhooks/hooks/{hook_id}`

Recovery: `safe-read`.

## patchHook

`PATCH /extensions/webhooks/hooks/{hook_id}`

Recovery: `refresh-before-edit`.

## deleteHook

`DELETE /extensions/webhooks/hooks/{hook_id}`

Recovery: `no-automatic-replay`.

## listHookDeliveries

`GET /extensions/webhooks/hooks/{hook_id}/deliveries`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `continuation_expired`
- `invalid_continuation`

## deliverWebhook

`POST /extensions/webhooks/hooks/{hook_id}/deliveries`

Recovery: `no-automatic-replay`.

## rotateHookSecret

`POST /extensions/webhooks/hooks/{hook_id}/secret`

Recovery: `no-automatic-replay`.

## getHookPermission

`GET /extensions/webhooks/permissions/{session_id}`

Recovery: `safe-read`.

## patchHookPermission

`PATCH /extensions/webhooks/permissions/{session_id}`

Recovery: `refresh-before-edit`.

## listWork

`GET /extensions/work/items`

Recovery: `safe-read`.

Documented HTTP problem codes:

- `invalid_request`
- `continuation_expired`
- `invalid_continuation`

## createWork

`POST /extensions/work/items`

Recovery: `no-automatic-replay`.

## getWork

`GET /extensions/work/items/{item_id}`

Recovery: `safe-read`.

## patchWork

`PATCH /extensions/work/items/{item_id}`

Recovery: `refresh-before-edit`.

## deleteWork

`DELETE /extensions/work/items/{item_id}`

Recovery: `no-automatic-replay`.
