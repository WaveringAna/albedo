//// The fixed vocabulary of daemon observations. Producers cannot supply
//// label strings. Each family declares all of its series, even at zero.

import albedo/telemetry/followup
import albedo_model as model

pub type Source {
  FailedSource
  OtherSource
  UnknownSource
}

pub type TerminalResult {
  TerminalSuccess
  TerminalError
  TerminalInterrupted
}

pub type NextCall {
  Check
  Repeat
  OtherCall
}

pub type Counter {
  DiscordSent
  DiscordTimeout
  DiscordAfterReply
  DiscordError
  AgentsSent
  AgentsError
  AgentsUnknown
  AgentsAfterCommit
  DeliveryLateSuccess
  DeliveryLateError
  DeliveryLateEvicted
  DeliveryNext(followup.Cause, NextCall, Bool)
  DeliveryLost(followup.Loss)
  DeliveryReported(followup.Cause)
  DeliveryMissing(followup.Cause)
  DeliveryFailed(followup.Cause)
  DeliveryInput(followup.Cause)
  DeliveryOutput(followup.Cause)
  QuotaDiscoveryReturned
  QuotaDiscoveryPartial
  QuotaDiscoveryCrashed
  InboxScanFailed
  InboxScanReturned
  ValidationCovered
  ValidationMissing
  ValidationParallel
  ValidationDisplay
  ValidationOutput
  ValidationTimeout
  ValidationRepeated
  RotationRateLimited
  RotationCredentialRejected
  RotationHop
  RotationWait
  RotationExhausted
  RetryConnection
  RetryTimeout
  RetryAcceptedTimeout
  RetryUnexpectedEnd
  RetryLooped
  RetryUnavailable
  RetryInterrupted
  AttemptAuth(model.Protocol)
  AttemptRateLimit(model.Protocol)
  AttemptTimeout(model.Protocol)
  AttemptNetwork(model.Protocol)
  AttemptInvalid(model.Protocol)
  AttemptServer(model.Protocol)
  AttemptOther(model.Protocol)
  QuotaPollSuccess
  QuotaPollReportError
  QuotaPollDriverError
  QuotaPollCrash
  QuotaResetSoon
  ScheduleAgeUnderMinute
  ScheduleAgeUnderHour
  ScheduleAgeHourPlus
  EventSocketSent
  EventSocketSendFailed
  EventSocketOversize
  EventSocketFollowLimit
  EventSocketBytes
  ReconnectStarted
  ReconnectRecovered
  ReconnectAbandoned
  CellTerminalDirect(TerminalResult)
  CellTerminalLate(TerminalResult)
  CellTerminalFinish(TerminalResult)
  InboxInserted
  InboxConsumed
  InboxDropped
  InboxConsumedAgeUnknown
  InboxConsumedAgeUnderSecond
  InboxConsumedAgeUnderMinute
  InboxConsumedAgeMinutePlus
  CheckpointFull
  CheckpointPartial
  CheckpointFailed
  CheckpointUnknown
  AdmissionPreparationReserved
  AdmissionObservationReserved
  AdmissionLifecycleReserved
  AdmissionControlReserved
  AdmissionContended
  AdmissionCleanupReserved
  AdmissionCleanupCoalesced
  AdmissionCreditTaken
  AdmissionCreditReleased
  AdmissionCreditUnknown
  ForwardHandoff
  ForwardAcknowledged
  ForwardRetry
  ForwardBounced
  ForwardPushFailed
  ForwardCollectFailed
  TurnOpened
  TurnSucceeded
  TurnCancelled
  TurnFailed
  TurnOpenFailed
  TurnFinishFailed
  RetryStarted
  CountSucceeded
  CountUnavailable
  CountFailed
  CountRaised
  SizeCounted
  SizeContinued
  SizeEstimated
  ToolStarted
  ToolRewritten
  ToolSucceeded
  ToolFailed
  ToolBlocked
  ToolUnavailable
  ToolUnknown
  ToolRefused
  ToolAborted
  ToolCommitFailed
  CellInvalid
  CellSucceeded
  CellBackgrounded
  CellFailed
  CellInterrupted
  CellBusy
  CellLost
  CellDetached
  CellUnavailable
  RerunSaved
  RerunRejected
  RerunSucceeded(Source)
  RerunFailed(Source)
  RerunInterrupted(Source)
  RerunAfterFailure
  SettledSuccess
  SettledError
  SettledInterrupted
  SettledUnavailable
  ProbeStarted
  ProbeAnswered
  ProbeAbandoned
  ProbeTick
  ProbeDisconnected
  AdmissionPreparationFull
  AdmissionObservationFull
  AdmissionLifecycleFull
  AdmissionControlFull
  AdmissionOversize
  AdmissionCleanupFull
  AdmissionCancelled
  AdmissionReleased
  WorkerStarted
  WorkerFinished
  WorkerExited
  HistoryHit
  HistoryRead
  HistoryReadFailed
  HistoryProjectionFailed
  CompactionAutomatic
  CompactionManual
  CompactionOverflow
  CompactionChanged
  CompactionUnchanged
  CompactionFailed
  CompactionCommitted
  StallGc
  StallSchedule
  StallHeap
  StallPort
  StallWake
  StallDropped
  StallSuppressed
  BusOverflow
  BusInvalidated
  HttpInformational
  HttpSuccess
  HttpRedirect
  HttpClientError
  HttpServerError
  HttpOther
  ScheduleTickSkipped
  ScheduleQueryFailed
  ScheduleTransferred
  ScheduleHeartbeatSkipped
  ScheduleLookupFailed
  ScheduleMoved
  ScheduleMoveCheckFailed
  ScheduleStale
  SchedulePosted
  SchedulePostFailed
  ScheduleAdvanceFailed
  StoreBatchCommitted
  StoreBatchFallback
  CountSkipped
  CountAnswered
  CountRefused
  CountInvalid
  CountTransportError
  BindingCovered
  BindingMissing
  BindingNested
  BindingSaturated
  StageOk
  StageCompileError
  StageRuntimeError
  StageInterrupted
  StageDeadline
  StageMemory
  ChildCreated
  ChildRejected
  PeerCreated
  PeerRejected
  JobCleanupFailed
  JobTimeout
  JobZero
  JobNonzero
  JobUnknown
  SpawnOk
  SpawnMissing
  SpawnInvalid
  StartOk
  StartMissing
  StartInvalid
}

pub type Gauge {
  QuotaDiscoveryState
  AdmissionOccupied
  AdmissionWaiting
  AdmissionOldestSeconds
  AdmissionTimestamp
  InboxDispatchRows
  InboxDispatchOldestSeconds
  InboxDispatchTimestamp
  QuotaAccountsAvailable
  QuotaAccountsNear
  QuotaAccountsExhausted
  QuotaAccountsUnknown
  QuotaAccountsStale
  QuotaSnapshotTimestamp
  CheckpointFrames
  CheckpointRemaining
  CheckpointTimestamp
}

pub const gauges = [
  Family(
    "albedo_quota_discovery_state",
    "Last observed quota discovery: 0 unknown, 1 disabled, 2 returned, 3 partial, 4 crashed.",
    [
      #(QuotaDiscoveryState, ""),
    ],
  ),
  Family(
    "albedo_runtime_public_occupied",
    "Occupied public slots at the latest owner sweep sample.",
    [
      #(AdmissionOccupied, ""),
    ],
  ),
  Family(
    "albedo_runtime_public_waiting",
    "Queued or forwarded public slots in the sample.",
    [
      #(AdmissionWaiting, ""),
    ],
  ),
  Family(
    "albedo_runtime_public_oldest_wait_seconds",
    "Age from reservation of the oldest waiting public slot at sampling, zero if none.",
    [
      #(AdmissionOldestSeconds, ""),
    ],
  ),
  Family(
    "albedo_runtime_public_sample_timestamp_seconds",
    "Unix time of the last public admission sample, zero when unavailable.",
    [
      #(AdmissionTimestamp, ""),
    ],
  ),
  Family(
    "albedo_inbox_dispatch_candidates",
    "Waiting rows matching the recipient query at the last successful scan, including holds.",
    [
      #(InboxDispatchRows, ""),
    ],
  ),
  Family(
    "albedo_inbox_dispatch_oldest_age_seconds",
    "Age at scan of oldest matching row, zero if empty or unknown.",
    [
      #(InboxDispatchOldestSeconds, ""),
    ],
  ),
  Family(
    "albedo_inbox_dispatch_timestamp_seconds",
    "Unix time of the latest recipient scan, zero before success or after error.",
    [
      #(InboxDispatchTimestamp, ""),
    ],
  ),
  Family(
    "albedo_quota_accounts",
    "Last discovery population by worst reported usage. Near starts at 80 percent.",
    [
      #(QuotaAccountsAvailable, "{band=\"below_80_percent\"}"),
      #(QuotaAccountsNear, "{band=\"near_limit\"}"),
      #(QuotaAccountsExhausted, "{band=\"exhausted\"}"),
      #(QuotaAccountsUnknown, "{band=\"unknown\"}"),
      #(QuotaAccountsStale, "{band=\"stale\"}"),
    ],
  ),
  Family(
    "albedo_quota_discovery_timestamp_seconds",
    "Unix time of last returned account discovery including partial replies, zero if unavailable.",
    [#(QuotaSnapshotTimestamp, "")],
  ),
  Family(
    "albedo_store_checkpoint_frames",
    "Frames in the WAL at the last valid passive checkpoint.",
    [#(CheckpointFrames, "")],
  ),
  Family(
    "albedo_store_checkpoint_remaining_frames",
    "Frames not backfilled at the last valid passive checkpoint.",
    [#(CheckpointRemaining, "")],
  ),
  Family(
    "albedo_store_checkpoint_timestamp_seconds",
    "Unix time of last passive checkpoint sample, zero if unavailable.",
    [#(CheckpointTimestamp, "")],
  ),
]

/// Label sets are complete, pre-encoded literals, never producer input.
pub type Family(a) {
  Family(name: String, help: String, series: List(#(a, String)))
}

pub const families = [
  Family(
    "albedo_delivery_writes_total",
    "Kernel Discord send or DM and agent creation RPC results. Timeout means unknown delivery. Unknown means coordinator crash.",
    [
      #(DiscordSent, "{action=\"discord\",outcome=\"success\"}"),
      #(DiscordTimeout, "{action=\"discord\",outcome=\"timeout\"}"),
      #(DiscordAfterReply, "{action=\"discord\",outcome=\"after_reply_error\"}"),
      #(DiscordError, "{action=\"discord\",outcome=\"error\"}"),
      #(AgentsSent, "{action=\"agents\",outcome=\"success\"}"),
      #(AgentsAfterCommit, "{action=\"agents\",outcome=\"after_commit_error\"}"),
      #(AgentsUnknown, "{action=\"agents\",outcome=\"unknown\"}"),
      #(AgentsError, "{action=\"agents\",outcome=\"error\"}"),
    ],
  ),
  Family(
    "albedo_delivery_late_replies_total",
    "Helper replies matched to Discord sends or DMs whose caller timed out. Not delivery receipts.",
    [
      #(DeliveryLateSuccess, "{outcome=\"success\"}"),
      #(DeliveryLateError, "{outcome=\"error\"}"),
    ],
  ),
  Family(
    "albedo_delivery_late_evictions_total",
    "Timed-out Discord calls retired without a matched helper reply.",
    [
      #(DeliveryLateEvicted, ""),
    ],
  ),
  Family(
    "albedo_delivery_followups_total",
    "First selected same-session RPC start within five minutes of Discord timeout or agent unknown/after_commit_error. Model indicates intervening turn ledger attempts.",
    [
      #(
        DeliveryNext(followup.Discord, Check, True),
        "{action=\"discord\",next=\"read\",model=\"yes\"}",
      ),
      #(
        DeliveryNext(followup.Discord, Check, False),
        "{action=\"discord\",next=\"read\",model=\"no\"}",
      ),
      #(
        DeliveryNext(followup.Discord, Repeat, True),
        "{action=\"discord\",next=\"write\",model=\"yes\"}",
      ),
      #(
        DeliveryNext(followup.Discord, Repeat, False),
        "{action=\"discord\",next=\"write\",model=\"no\"}",
      ),
      #(
        DeliveryNext(followup.Discord, OtherCall, True),
        "{action=\"discord\",next=\"other\",model=\"yes\"}",
      ),
      #(
        DeliveryNext(followup.Discord, OtherCall, False),
        "{action=\"discord\",next=\"other\",model=\"no\"}",
      ),
      #(
        DeliveryNext(followup.Agents, Check, True),
        "{action=\"agents\",next=\"read\",model=\"yes\"}",
      ),
      #(
        DeliveryNext(followup.Agents, Check, False),
        "{action=\"agents\",next=\"read\",model=\"no\"}",
      ),
      #(
        DeliveryNext(followup.Agents, Repeat, True),
        "{action=\"agents\",next=\"write\",model=\"yes\"}",
      ),
      #(
        DeliveryNext(followup.Agents, Repeat, False),
        "{action=\"agents\",next=\"write\",model=\"no\"}",
      ),
      #(
        DeliveryNext(followup.Agents, OtherCall, True),
        "{action=\"agents\",next=\"other\",model=\"yes\"}",
      ),
      #(
        DeliveryNext(followup.Agents, OtherCall, False),
        "{action=\"agents\",next=\"other\",model=\"no\"}",
      ),
    ],
  ),
  Family(
    "albedo_delivery_followup_losses_total",
    "Bounded tracking exceptions. Expiry is counted on access, not by a timer.",
    [
      #(DeliveryLost(followup.Displaced), "{reason=\"displaced\"}"),
      #(DeliveryLost(followup.Expired), "{reason=\"expired\"}"),
      #(DeliveryLost(followup.Contended), "{reason=\"contended\"}"),
    ],
  ),
  Family(
    "albedo_delivery_check_requests_total",
    "Turn request writes observed before a first follow-up read, by token availability. Not causal attribution.",
    [
      #(
        DeliveryReported(followup.Discord),
        "{action=\"discord\",report=\"present\"}",
      ),
      #(
        DeliveryMissing(followup.Discord),
        "{action=\"discord\",report=\"unknown\"}",
      ),
      #(
        DeliveryFailed(followup.Discord),
        "{action=\"discord\",report=\"write_failed\"}",
      ),
      #(
        DeliveryReported(followup.Agents),
        "{action=\"agents\",report=\"present\"}",
      ),
      #(
        DeliveryMissing(followup.Agents),
        "{action=\"agents\",report=\"unknown\"}",
      ),
      #(
        DeliveryFailed(followup.Agents),
        "{action=\"agents\",report=\"write_failed\"}",
      ),
    ],
  ),
  Family(
    "albedo_delivery_check_tokens_total",
    "Reported turn tokens between the triggering result and a first follow-up read. Subset of ledger totals.",
    [
      #(
        DeliveryInput(followup.Discord),
        "{action=\"discord\",direction=\"input\"}",
      ),
      #(
        DeliveryOutput(followup.Discord),
        "{action=\"discord\",direction=\"output\"}",
      ),
      #(
        DeliveryInput(followup.Agents),
        "{action=\"agents\",direction=\"input\"}",
      ),
      #(
        DeliveryOutput(followup.Agents),
        "{action=\"agents\",direction=\"output\"}",
      ),
    ],
  ),
  Family(
    "albedo_quota_discoveries_total",
    "Observed discovery replies or worker deaths, not individual account polls.",
    [
      #(QuotaDiscoveryReturned, "{outcome=\"returned\"}"),
      #(QuotaDiscoveryPartial, "{outcome=\"partial\"}"),
      #(QuotaDiscoveryCrashed, "{outcome=\"crashed\"}"),
    ],
  ),
  Family(
    "albedo_inbox_dispatch_scans_total",
    "Recipient scans from dispatch or restore.",
    [
      #(InboxScanFailed, "{outcome=\"error\"}"),
      #(InboxScanReturned, "{outcome=\"returned\"}"),
    ],
  ),
  Family(
    "albedo_binding_error_reports_total",
    "Availability of selected validation counters in covered Python executions.",
    [
      #(ValidationCovered, "{report=\"present\"}"),
      #(ValidationMissing, "{report=\"missing\"}"),
    ],
  ),
  Family(
    "albedo_binding_errors_total",
    "Selected argument rejections, even when caught.",
    [
      #(ValidationParallel, "{reason=\"parallel_argument\"}"),
      #(ValidationDisplay, "{reason=\"display_content\"}"),
      #(ValidationOutput, "{reason=\"output_limit\"}"),
      #(ValidationTimeout, "{reason=\"run_timeout\"}"),
    ],
  ),
  Family(
    "albedo_binding_error_repeats_total",
    "Additional rejections of the same selected reason within one Python execution.",
    [
      #(ValidationRepeated, ""),
    ],
  ),
  Family(
    "albedo_cell_rerun_outcomes_total",
    "Committed rerun results by source status at preparation, not proof of semantic repair.",
    [
      #(RerunSucceeded(FailedSource), "{source=\"error\",outcome=\"success\"}"),
      #(RerunFailed(FailedSource), "{source=\"error\",outcome=\"error\"}"),
      #(
        RerunInterrupted(FailedSource),
        "{source=\"error\",outcome=\"interrupted\"}",
      ),
      #(RerunSucceeded(OtherSource), "{source=\"other\",outcome=\"success\"}"),
      #(RerunFailed(OtherSource), "{source=\"other\",outcome=\"error\"}"),
      #(
        RerunInterrupted(OtherSource),
        "{source=\"other\",outcome=\"interrupted\"}",
      ),
      #(
        RerunSucceeded(UnknownSource),
        "{source=\"unknown\",outcome=\"success\"}",
      ),
      #(RerunFailed(UnknownSource), "{source=\"unknown\",outcome=\"error\"}"),
      #(
        RerunInterrupted(UnknownSource),
        "{source=\"unknown\",outcome=\"interrupted\"}",
      ),
    ],
  ),
  Family(
    "albedo_sdk_rotation_events_total",
    "SDK stream refusals and recovery actions, not unique accounts.",
    [
      #(RotationRateLimited, "{event=\"rate_limited\"}"),
      #(RotationCredentialRejected, "{event=\"credential_rejected\"}"),
      #(RotationHop, "{event=\"immediate_retry\"}"),
      #(RotationWait, "{event=\"wait\"}"),
      #(RotationExhausted, "{event=\"stopped\"}"),
    ],
  ),
  Family(
    "albedo_model_retry_decisions_total",
    "Turn retries entering backoff, even if interrupted.",
    [
      #(RetryConnection, "{reason=\"connection\"}"),
      #(RetryTimeout, "{reason=\"timeout\"}"),
      #(RetryAcceptedTimeout, "{reason=\"accepted_timeout\"}"),
      #(RetryUnexpectedEnd, "{reason=\"unexpected_end\"}"),
      #(RetryLooped, "{reason=\"looped\"}"),
      #(RetryUnavailable, "{reason=\"unavailable\"}"),
    ],
  ),
  Family(
    "albedo_model_retry_interruptions_total",
    "Turn retry waits interrupted by a stop.",
    [#(RetryInterrupted, "")],
  ),
  Family(
    "albedo_session_model_attempt_errors_total",
    "Tracked stream errors after the restart gate. Rate limit includes out of credit. Excludes cancellations.",
    [
      #(
        AttemptAuth(model.Responses),
        "{api_protocol=\"responses\",reason=\"auth\"}",
      ),
      #(
        AttemptRateLimit(model.Responses),
        "{api_protocol=\"responses\",reason=\"rate_limit\"}",
      ),
      #(
        AttemptTimeout(model.Responses),
        "{api_protocol=\"responses\",reason=\"timeout\"}",
      ),
      #(
        AttemptNetwork(model.Responses),
        "{api_protocol=\"responses\",reason=\"network\"}",
      ),
      #(
        AttemptInvalid(model.Responses),
        "{api_protocol=\"responses\",reason=\"invalid\"}",
      ),
      #(
        AttemptServer(model.Responses),
        "{api_protocol=\"responses\",reason=\"server\"}",
      ),
      #(
        AttemptOther(model.Responses),
        "{api_protocol=\"responses\",reason=\"other\"}",
      ),
      #(
        AttemptAuth(model.ChatCompletions),
        "{api_protocol=\"chat_completions\",reason=\"auth\"}",
      ),
      #(
        AttemptRateLimit(model.ChatCompletions),
        "{api_protocol=\"chat_completions\",reason=\"rate_limit\"}",
      ),
      #(
        AttemptTimeout(model.ChatCompletions),
        "{api_protocol=\"chat_completions\",reason=\"timeout\"}",
      ),
      #(
        AttemptNetwork(model.ChatCompletions),
        "{api_protocol=\"chat_completions\",reason=\"network\"}",
      ),
      #(
        AttemptInvalid(model.ChatCompletions),
        "{api_protocol=\"chat_completions\",reason=\"invalid\"}",
      ),
      #(
        AttemptServer(model.ChatCompletions),
        "{api_protocol=\"chat_completions\",reason=\"server\"}",
      ),
      #(
        AttemptOther(model.ChatCompletions),
        "{api_protocol=\"chat_completions\",reason=\"other\"}",
      ),
    ],
  ),
  Family(
    "albedo_quota_polls_total",
    "Completed account polls including driver failures and crashes.",
    [
      #(QuotaPollSuccess, "{outcome=\"success\"}"),
      #(QuotaPollReportError, "{outcome=\"report_error\"}"),
      #(QuotaPollDriverError, "{outcome=\"driver_error\"}"),
      #(QuotaPollCrash, "{outcome=\"crash\"}"),
    ],
  ),
  Family(
    "albedo_quota_polls_reset_soon_total",
    "Successful polls with at least one reported reset in the next 15 minutes.",
    [#(QuotaResetSoon, "")],
  ),
  Family(
    "albedo_schedule_occurrences_total",
    "Occurrences reached by age at the due query, including retries.",
    [
      #(ScheduleAgeUnderMinute, "{age=\"under_1m\"}"),
      #(ScheduleAgeUnderHour, "{age=\"1m_to_under_1h\"}"),
      #(ScheduleAgeHourPlus, "{age=\"1h_or_more\"}"),
    ],
  ),
  Family(
    "albedo_event_socket_sends_total",
    "Live event WebSocket send results, not client acknowledgements.",
    [
      #(EventSocketSent, "{outcome=\"success\"}"),
      #(EventSocketSendFailed, "{outcome=\"error\"}"),
    ],
  ),
  Family(
    "albedo_event_socket_refusals_total",
    "Live event WebSocket local limit rejections.",
    [
      #(EventSocketOversize, "{reason=\"oversize\"}"),
      #(EventSocketFollowLimit, "{reason=\"follow_limit\"}"),
    ],
  ),
  Family(
    "albedo_event_socket_payload_bytes_total",
    "UTF-8 payload bytes in successful live event WebSocket sends.",
    [#(EventSocketBytes, "")],
  ),
  Family(
    "albedo_kernel_reconnect_events_total",
    "Runtime bridge recovery transitions, not individual dial attempts.",
    [
      #(ReconnectStarted, "{event=\"started\"}"),
      #(ReconnectRecovered, "{event=\"recovered\"}"),
      #(ReconnectAbandoned, "{event=\"abandoned\"}"),
    ],
  ),
  Family(
    "albedo_kernel_cell_terminals_total",
    "Timed driver terminal observations by completion path and reported outcome.",
    [
      #(
        CellTerminalDirect(TerminalSuccess),
        "{path=\"direct\",outcome=\"success\"}",
      ),
      #(
        CellTerminalDirect(TerminalError),
        "{path=\"direct\",outcome=\"error\"}",
      ),
      #(
        CellTerminalDirect(TerminalInterrupted),
        "{path=\"direct\",outcome=\"interrupted\"}",
      ),
      #(
        CellTerminalLate(TerminalSuccess),
        "{path=\"late\",outcome=\"success\"}",
      ),
      #(CellTerminalLate(TerminalError), "{path=\"late\",outcome=\"error\"}"),
      #(
        CellTerminalLate(TerminalInterrupted),
        "{path=\"late\",outcome=\"interrupted\"}",
      ),
      #(
        CellTerminalFinish(TerminalSuccess),
        "{path=\"finish\",outcome=\"success\"}",
      ),
      #(
        CellTerminalFinish(TerminalError),
        "{path=\"finish\",outcome=\"error\"}",
      ),
      #(
        CellTerminalFinish(TerminalInterrupted),
        "{path=\"finish\",outcome=\"interrupted\"}",
      ),
    ],
  ),
  Family(
    "albedo_inbox_events_total",
    "Committed mail operations, not net queue depth or all deletions.",
    [
      #(InboxInserted, "{event=\"inserted\"}"),
      #(InboxConsumed, "{event=\"consumed\"}"),
      #(InboxDropped, "{event=\"explicit_drop\"}"),
    ],
  ),
  Family(
    "albedo_inbox_consumed_total",
    "Age breakdown of inbox consumed events at receipt, including holds.",
    [
      #(InboxConsumedAgeUnknown, "{age=\"unknown\"}"),
      #(InboxConsumedAgeUnderSecond, "{age=\"under_1s\"}"),
      #(InboxConsumedAgeUnderMinute, "{age=\"1s_to_under_1m\"}"),
      #(InboxConsumedAgeMinutePlus, "{age=\"1m_or_more\"}"),
    ],
  ),
  Family(
    "albedo_store_checkpoints_total",
    "Passive SQLite backfill results, not frame counts.",
    [
      #(CheckpointFull, "{outcome=\"full\"}"),
      #(CheckpointPartial, "{outcome=\"partial\"}"),
      #(CheckpointFailed, "{outcome=\"error\"}"),
      #(CheckpointUnknown, "{outcome=\"unknown\"}"),
    ],
  ),
  Family(
    "albedo_runtime_reservations_total",
    "Public runtime slot acquisitions by lane.",
    [
      #(AdmissionPreparationReserved, "{lane=\"preparation\"}"),
      #(AdmissionObservationReserved, "{lane=\"observation\"}"),
      #(AdmissionLifecycleReserved, "{lane=\"lifecycle\"}"),
      #(AdmissionControlReserved, "{lane=\"control\"}"),
    ],
  ),
  Family(
    "albedo_runtime_reservation_reprobes_total",
    "Public reservations requiring more than one slot probe.",
    [#(AdmissionContended, "")],
  ),
  Family(
    "albedo_runtime_cleanup_events_total",
    "Runtime cleanup requests and generation credit transitions.",
    [
      #(AdmissionCleanupReserved, "{event=\"reserved\"}"),
      #(AdmissionCleanupCoalesced, "{event=\"coalesced\"}"),
      #(AdmissionCreditTaken, "{event=\"credit_taken\"}"),
      #(AdmissionCreditReleased, "{event=\"credit_released\"}"),
      #(AdmissionCreditUnknown, "{event=\"credit_unknown\"}"),
    ],
  ),
  Family(
    "albedo_forwarding_events_total",
    "Mail forwarding operations, not distinct messages.",
    [
      #(ForwardHandoff, "{event=\"handoff\"}"),
      #(ForwardAcknowledged, "{event=\"acknowledged\"}"),
      #(ForwardRetry, "{event=\"retry\"}"),
      #(ForwardBounced, "{event=\"bounced\"}"),
      #(ForwardPushFailed, "{event=\"push_failed\"}"),
      #(ForwardCollectFailed, "{event=\"collect_failed\"}"),
    ],
  ),
  Family(
    "albedo_turn_openings_total",
    "Ordinary input write replies. Only opened starts a turn lifetime.",
    [
      #(TurnOpened, "{outcome=\"opened\"}"),
      #(TurnOpenFailed, "{outcome=\"failed\"}"),
    ],
  ),
  Family(
    "albedo_turn_outcomes_total",
    "Observed worker results at settlement, independent of finish writes.",
    [
      #(TurnSucceeded, "{outcome=\"success\"}"),
      #(TurnCancelled, "{outcome=\"cancelled\"}"),
      #(TurnFailed, "{outcome=\"error\"}"),
    ],
  ),
  Family(
    "albedo_turn_finish_write_failures_total",
    "Failed finish writes, even after successful worker results.",
    [
      #(TurnFinishFailed, ""),
    ],
  ),
  Family(
    "albedo_session_model_retries_total",
    "Turn retries that reached the provider stream.",
    [#(RetryStarted, "")],
  ),
  Family(
    "albedo_model_input_counts_total",
    "Model-loop sizing count decisions, not HTTP attempts.",
    [
      #(CountSucceeded, "{outcome=\"success\"}"),
      #(CountUnavailable, "{outcome=\"unavailable\"}"),
      #(CountFailed, "{outcome=\"error\"}"),
      #(CountRaised, "{outcome=\"raised\"}"),
    ],
  ),
  Family(
    "albedo_model_input_sizes_total",
    "Request sizing results by source.",
    [
      #(SizeCounted, "{source=\"endpoint\"}"),
      #(SizeContinued, "{source=\"continued\"}"),
      #(SizeEstimated, "{source=\"estimated\"}"),
    ],
  ),
  Family(
    "albedo_tool_starts_total",
    "Outer model tool calls admitted for execution.",
    [#(ToolStarted, "")],
  ),
  Family(
    "albedo_tool_rewrites_total",
    "Model binding calls rewritten as Python cells.",
    [#(ToolRewritten, "")],
  ),
  Family(
    "albedo_tool_outcomes_total",
    "Observed outer tool invocation results before commit.",
    [
      #(ToolSucceeded, "{outcome=\"success\"}"),
      #(ToolFailed, "{outcome=\"error\"}"),
      #(ToolBlocked, "{outcome=\"blocked\"}"),
      #(ToolUnavailable, "{outcome=\"unavailable\"}"),
      #(ToolUnknown, "{outcome=\"unknown\"}"),
      #(ToolRefused, "{outcome=\"refused\"}"),
      #(ToolAborted, "{outcome=\"aborted\"}"),
    ],
  ),
  Family(
    "albedo_tool_commit_failures_total",
    "Tool result commits that failed or were not confirmed with one row.",
    [#(ToolCommitFailed, "")],
  ),
  Family(
    "albedo_python_tool_results_total",
    "Initial Python tool results, not final cell completions.",
    [
      #(CellInvalid, "{outcome=\"invalid\"}"),
      #(CellSucceeded, "{outcome=\"success\"}"),
      #(CellBackgrounded, "{outcome=\"backgrounded\"}"),
      #(CellFailed, "{outcome=\"error\"}"),
      #(CellInterrupted, "{outcome=\"interrupted\"}"),
      #(CellBusy, "{outcome=\"busy\"}"),
      #(CellLost, "{outcome=\"lost\"}"),
      #(CellDetached, "{outcome=\"detached\"}"),
      #(CellUnavailable, "{outcome=\"unavailable\"}"),
    ],
  ),
  Family(
    "albedo_cell_reruns_total",
    "Explicit saved cell rerun events, excluding compile-only checks.",
    [
      #(RerunSaved, "{event=\"saved\"}"),
      #(RerunRejected, "{event=\"rejected\"}"),
      #(RerunAfterFailure, "{event=\"after_failure\"}"),
    ],
  ),
  Family(
    "albedo_cell_settlements_total",
    "Confirmed terminal journal writes including runtime cells and nested reruns.",
    [
      #(SettledSuccess, "{outcome=\"success\"}"),
      #(SettledError, "{outcome=\"error\"}"),
      #(SettledInterrupted, "{outcome=\"interrupted\"}"),
      #(SettledUnavailable, "{outcome=\"unavailable\"}"),
    ],
  ),
  Family(
    "albedo_kernel_probe_events_total",
    "Kernel probe transitions. Several unanswered ticks may refer to one probe.",
    [
      #(ProbeStarted, "{event=\"started\"}"),
      #(ProbeAnswered, "{event=\"answered\"}"),
      #(ProbeAbandoned, "{event=\"abandoned\"}"),
      #(ProbeTick, "{event=\"unanswered_tick\"}"),
      #(ProbeDisconnected, "{event=\"disconnected\"}"),
    ],
  ),
  Family(
    "albedo_runtime_full_total",
    "Public slot refusals due to full lanes, not current occupancy.",
    [
      #(AdmissionPreparationFull, "{lane=\"preparation\"}"),
      #(AdmissionObservationFull, "{lane=\"observation\"}"),
      #(AdmissionLifecycleFull, "{lane=\"lifecycle\"}"),
      #(AdmissionControlFull, "{lane=\"control\"}"),
    ],
  ),
  Family(
    "albedo_runtime_admission_events_total",
    "Runtime reservation events, not distinct worker executions.",
    [
      #(AdmissionOversize, "{event=\"oversize\"}"),
      #(AdmissionCleanupFull, "{event=\"cleanup_full\"}"),
      #(AdmissionCancelled, "{event=\"cancelled\"}"),
      #(AdmissionReleased, "{event=\"released\"}"),
    ],
  ),
  Family(
    "albedo_runtime_worker_events_total",
    "Runtime worker lifecycle events.",
    [
      #(WorkerStarted, "{event=\"started\"}"),
      #(WorkerFinished, "{event=\"finished\"}"),
      #(WorkerExited, "{event=\"exited\"}"),
    ],
  ),
  Family(
    "albedo_history_events_total",
    "Session history load and projection events. Failures are subsets of attempts.",
    [
      #(HistoryHit, "{event=\"cached\"}"),
      #(HistoryRead, "{event=\"read\"}"),
      #(HistoryReadFailed, "{event=\"read_failed\"}"),
      #(HistoryProjectionFailed, "{event=\"projection_failed\"}"),
    ],
  ),
  Family(
    "albedo_compaction_starts_total",
    "Folds started by trigger.",
    [
      #(CompactionAutomatic, "{trigger=\"automatic\"}"),
      #(CompactionManual, "{trigger=\"manual\"}"),
      #(CompactionOverflow, "{trigger=\"overflow\"}"),
    ],
  ),
  Family(
    "albedo_compaction_outcomes_total",
    "Returned folds by result. Projection can fail after commit.",
    [
      #(CompactionChanged, "{outcome=\"changed\"}"),
      #(CompactionUnchanged, "{outcome=\"unchanged\"}"),
      #(CompactionFailed, "{outcome=\"failed\"}"),
    ],
  ),
  Family(
    "albedo_compaction_commits_total",
    "Observed fold commits, independent of final projection.",
    [
      #(CompactionCommitted, ""),
    ],
  ),
  Family(
    "albedo_runtime_stalls_total",
    "System monitor observations before log suppression.",
    [
      #(StallGc, "{event=\"long_gc\"}"),
      #(StallSchedule, "{event=\"long_schedule\"}"),
      #(StallHeap, "{event=\"large_heap\"}"),
      #(StallPort, "{event=\"busy_port\"}"),
      #(StallWake, "{event=\"late_wake\"}"),
    ],
  ),
  Family(
    "albedo_runtime_stall_log_omissions_total",
    "Omitted monitor log lines, not additional stalls.",
    [
      #(StallDropped, "{reason=\"queue_drop\"}"),
      #(StallSuppressed, "{reason=\"rate_limited\"}"),
    ],
  ),
  Family(
    "albedo_subscriber_events_total",
    "Subscriber queue transitions, not published events.",
    [
      #(BusOverflow, "{event=\"overflow\"}"),
      #(BusInvalidated, "{event=\"invalidated\"}"),
    ],
  ),
  Family(
    "albedo_http_responses_total",
    "Daemon responses by handler status class, including upgrade setup.",
    [
      #(HttpInformational, "{class=\"1xx\"}"),
      #(HttpSuccess, "{class=\"2xx\"}"),
      #(HttpRedirect, "{class=\"3xx\"}"),
      #(HttpClientError, "{class=\"4xx\"}"),
      #(HttpServerError, "{class=\"5xx\"}"),
      #(HttpOther, "{class=\"other\"}"),
    ],
  ),
  Family(
    "albedo_schedule_events_total",
    "Dispatcher tick skips, query failures and observed due occurrence outcomes.",
    [
      #(ScheduleTickSkipped, "{event=\"tick_skipped\"}"),
      #(ScheduleQueryFailed, "{event=\"query_failed\"}"),
      #(ScheduleTransferred, "{event=\"transferred\"}"),
      #(ScheduleHeartbeatSkipped, "{event=\"heartbeat_skipped\"}"),
      #(ScheduleLookupFailed, "{event=\"lookup_failed\"}"),
      #(ScheduleMoved, "{event=\"moved\"}"),
      #(ScheduleMoveCheckFailed, "{event=\"move_check_failed\"}"),
      #(ScheduleStale, "{event=\"stale\"}"),
      #(SchedulePosted, "{event=\"posted\"}"),
      #(SchedulePostFailed, "{event=\"post_failed\"}"),
      #(ScheduleAdvanceFailed, "{event=\"advance_failed\"}"),
    ],
  ),
  Family(
    "albedo_store_batches_total",
    "Grouped writer batches, excluding standalone runs.",
    [
      #(StoreBatchCommitted, "{outcome=\"committed\"}"),
      #(StoreBatchFallback, "{outcome=\"fallback\"}"),
    ],
  ),
  Family(
    "albedo_sdk_count_requests_total",
    "SDK token count decisions and exchange results, not physical sends.",
    [
      #(CountSkipped, "{outcome=\"skipped\"}"),
      #(CountAnswered, "{outcome=\"answered\"}"),
      #(CountRefused, "{outcome=\"refused\"}"),
      #(CountInvalid, "{outcome=\"invalid\"}"),
      #(CountTransportError, "{outcome=\"transport_error\"}"),
    ],
  ),
  Family(
    "albedo_python_observations_total",
    "Observation coverage on confirmed terminal Python results. Saturation is a subset of covered.",
    [
      #(BindingCovered, "{event=\"covered\"}"),
      #(BindingMissing, "{event=\"missing\"}"),
      #(BindingNested, "{event=\"nested\"}"),
      #(BindingSaturated, "{event=\"saturated\"}"),
    ],
  ),
  Family(
    "albedo_python_execution_total",
    "Observed top-level Python executions by termination stage.",
    [
      #(StageOk, "{stage=\"ok\"}"),
      #(StageCompileError, "{stage=\"compile_error\"}"),
      #(StageRuntimeError, "{stage=\"runtime_error\"}"),
      #(StageInterrupted, "{stage=\"interrupted\"}"),
      #(StageDeadline, "{stage=\"deadline\"}"),
      #(StageMemory, "{stage=\"memory\"}"),
    ],
  ),
  Family(
    "albedo_agent_selections_total",
    "Local selection checks. Missing selection means neither model nor prompts.",
    [
      #(SpawnOk, "{kind=\"child\",outcome=\"accepted\"}"),
      #(SpawnMissing, "{kind=\"child\",outcome=\"missing_selection\"}"),
      #(SpawnInvalid, "{kind=\"child\",outcome=\"invalid\"}"),
      #(StartOk, "{kind=\"peer\",outcome=\"accepted\"}"),
      #(StartMissing, "{kind=\"peer\",outcome=\"missing_selection\"}"),
      #(StartInvalid, "{kind=\"peer\",outcome=\"invalid\"}"),
    ],
  ),
  Family(
    "albedo_agent_creation_total",
    "Coordinator creation replies, not task results or local checks.",
    [
      #(ChildCreated, "{kind=\"child\",outcome=\"created\"}"),
      #(ChildRejected, "{kind=\"child\",outcome=\"error\"}"),
      #(PeerCreated, "{kind=\"peer\",outcome=\"created\"}"),
      #(PeerRejected, "{kind=\"peer\",outcome=\"error\"}"),
    ],
  ),
  Family(
    "albedo_kernel_job_releases_total",
    "Tracked job group releases. Nonzero status can be intentional.",
    [
      #(JobTimeout, "{outcome=\"timeout\"}"),
      #(JobZero, "{outcome=\"zero\"}"),
      #(JobNonzero, "{outcome=\"nonzero\"}"),
      #(JobUnknown, "{outcome=\"unknown\"}"),
    ],
  ),
  Family(
    "albedo_kernel_job_cleanup_failures_total",
    "Cleanup failure reports. A single job can report several.",
    [
      #(JobCleanupFailed, ""),
    ],
  ),
]

pub type Duration {
  QuotaPoll
  EventSocketSend
  ScheduleTickLateness
  KernelReconnect
  CellTerminal
  Checkpoint
  ForwardPush
  ForwardCollect
  TurnOpening
  TurnLifetime
  TurnSettlement
  RetryBackoff
  Preparation
  Sizing
  CountCallback
  ToolWait
  CellReply
  ProbeRoundtrip
  AdmissionWait
  WorkerService
  HistoryLoad
  HistoryProjection
  Compaction
  StallLateness
  HttpResponse
  ScheduleDispatch
  WriterWait
  WriterCallback
  BatchCommit
  ReaderWait
  CaptureWait
  CountExchange
  AgentCreation
}

pub type Timing {
  Timing(phase: Duration, name: String, help: String, bounds_ms: List(Int))
}

const short = [1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 15_000, 30_000]

const long = [
  10,
  50,
  100,
  250,
  500,
  1000,
  2500,
  5000,
  10_000,
  30_000,
  60_000,
  120_000,
  180_000,
  300_000,
  600_000,
  1_800_000,
]

// Short service and queue intervals have a one-millisecond first bucket.
const fast = [1, 5, 25, 100, 500, 1000, 5000, 30_000]

const delayed = [1000, 2000, 5000, 10_000, 30_000, 60_000]

pub const timings = [
  Timing(
    QuotaPoll,
    "albedo_quota_poll_duration_seconds",
    "Account poll dispatch to reply or crash including persistence.",
    short,
  ),
  Timing(
    EventSocketSend,
    "albedo_event_socket_send_duration_seconds",
    "Event WebSocket send time including framing, excluding JSON encoding.",
    fast,
  ),
  Timing(
    ScheduleTickLateness,
    "albedo_schedule_tick_lateness_duration_seconds",
    "Dispatcher wake lateness beyond the scheduled delay.",
    fast,
  ),
  Timing(
    KernelReconnect,
    "albedo_kernel_reconnect_duration_seconds",
    "Runtime bridge loss to successful recovery.",
    long,
  ),
  Timing(
    CellTerminal,
    "albedo_kernel_cell_terminal_duration_seconds",
    "Tracked cell start to terminal observation including background work.",
    long,
  ),
  Timing(
    Checkpoint,
    "albedo_store_checkpoint_duration_seconds",
    "Passive SQLite backfill attempts.",
    fast,
  ),
  Timing(
    ForwardPush,
    "albedo_forward_push_duration_seconds",
    "Remote mail push calls.",
    short,
  ),
  Timing(
    ForwardCollect,
    "albedo_forward_collect_duration_seconds",
    "Remote mail collection calls including long polls.",
    [10, 100, 1000, 10_000, 30_000, 60_000, 180_000, 300_000, 360_000],
  ),
  Timing(
    AgentCreation,
    "albedo_agent_creation_duration_seconds",
    "Child and peer creation at the session coordinator.",
    short,
  ),
  Timing(
    TurnOpening,
    "albedo_turn_open_duration_seconds",
    "Ordinary turn opening through the input commit callback.",
    short,
  ),
  Timing(
    TurnLifetime,
    "albedo_turn_duration_seconds",
    "Ordinary turn lifetime including settlement.",
    long,
  ),
  Timing(
    TurnSettlement,
    "albedo_turn_settlement_duration_seconds",
    "Ordinary turn finish write through its callback.",
    short,
  ),
  Timing(
    RetryBackoff,
    "albedo_model_retry_backoff_duration_seconds",
    "Time spent waiting for a model retry, including interrupted waits.",
    short,
  ),
  Timing(
    Preparation,
    "albedo_model_preparation_duration_seconds",
    "Model-loop preparation including sizing and any compaction.",
    long,
  ),
  Timing(
    Sizing,
    "albedo_model_input_sizing_duration_seconds",
    "Request sizing including any count callback.",
    short,
  ),
  Timing(
    CountCallback,
    "albedo_model_input_count_duration_seconds",
    "Provider input count callback, including any local refusal.",
    short,
  ),
  Timing(
    ToolWait,
    "albedo_tool_wait_duration_seconds",
    "Outer tool invocation including hooks and acquisition, excluding result commit.",
    long,
  ),
  Timing(
    CellReply,
    "albedo_python_cell_reply_duration_seconds",
    "Time to the initial Python cell execution reply.",
    long,
  ),
  Timing(
    ProbeRoundtrip,
    "albedo_kernel_probe_roundtrip_duration_seconds",
    "Kernel probe dispatch to matching pong.",
    short,
  ),
  Timing(
    AdmissionWait,
    "albedo_runtime_admission_wait_duration_seconds",
    "Runtime reservation to the first Forwarded to Running transition.",
    short,
  ),
  Timing(
    WorkerService,
    "albedo_runtime_worker_service_duration_seconds",
    "Runtime worker service time.",
    long,
  ),
  Timing(
    HistoryLoad,
    "albedo_history_load_duration_seconds",
    "Session history entry reads, including partial reads.",
    fast,
  ),
  Timing(
    HistoryProjection,
    "albedo_history_projection_duration_seconds",
    "Projection of loaded session entries for the model.",
    fast,
  ),
  Timing(
    Compaction,
    "albedo_compaction_duration_seconds",
    "Started fold through the returned preparation result.",
    long,
  ),
  Timing(
    StallLateness,
    "albedo_runtime_stall_lateness_duration_seconds",
    "Late monitor wake excess above the scheduled wake time.",
    delayed,
  ),
  Timing(
    HttpResponse,
    "albedo_http_response_duration_seconds",
    "Daemon handler and coding time, including upgrade setup.",
    fast,
  ),
  Timing(
    ScheduleDispatch,
    "albedo_schedule_dispatch_duration_seconds",
    "Tick worker execution including maintenance and mail.",
    fast,
  ),
  Timing(
    WriterWait,
    "albedo_store_writer_wait_duration_seconds",
    "Writer submission to first dispatch per logical run.",
    fast,
  ),
  Timing(
    WriterCallback,
    "albedo_store_writer_callback_duration_seconds",
    "Writer callback time per attempt including batch fallback.",
    fast,
  ),
  Timing(
    BatchCommit,
    "albedo_store_batch_commit_duration_seconds",
    "Grouped writer commit attempts.",
    fast,
  ),
  Timing(
    ReaderWait,
    "albedo_store_reader_wait_duration_seconds",
    "Ordinary reader pool submission to callback start.",
    fast,
  ),
  Timing(
    CaptureWait,
    "albedo_store_capture_wait_duration_seconds",
    "Capture reader pool submission to callback start.",
    fast,
  ),
  Timing(
    CountExchange,
    "albedo_sdk_count_exchange_duration_seconds",
    "SDK count exchange including response decoding.",
    short,
  ),
]
