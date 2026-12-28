package acp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	sdk "github.com/coder/acp-go-sdk"
)

// streamFunc subscribes to one session's events and calls subscribed once the
// daemon accepts the follow.
type streamFunc func(context.Context, func(daemon.StreamEvent) error, func()) error

type session struct {
	sessionState
	reconciler

	ctx              context.Context
	bufferFailure    error
	watch            streamFunc
	client           *daemon.ChatClient
	replayCancel     context.CancelFunc
	ready            <-chan struct{}
	closeWait        chan struct{} // signalled after the outstanding prompt response is written
	io               *sessionIO
	backend          Backend
	cancelSession    context.CancelFunc
	acceptedKeys     map[string]string
	seenMessages     map[string]bool
	held             []*activity
	id               string
	cwd              string
	settings         app.ACPSettings
	cursor           protocol.Cursor
	buffered         []daemon.StreamEvent
	servers          []protocol.ACPMCPServer
	resources        sessionResources
	usage            usageState
	lease            protocol.ACPLease
	keyHistoryCutoff int64
	// observedHistory is the newest transcript position this session has
	// seen; a reattach must report the same cutoff.
	observedHistory int64
	historyCutoff   int64
	bufferedBytes   int
	mu              sync.Mutex
	// compactionEnabled is whether the editor advertised compaction updates.
	compactionEnabled bool
	// notices is whether the editor advertised notice updates.
	notices bool
	// warnings are the attach's, until the editor has been told them.
	warnings []string
	// heldNotes wait for the turn to end, for an editor without notices.
	heldNotes    []heldNote
	droppedNotes int
	planUpdates  bool
	v2           bool
	replayV2     bool
}

func (a *adapter) newSession(attachment protocol.ACPAttachment) *session {
	ctx, cancel := context.WithCancel(a.ctx)
	current := &session{
		io:              &a.sessionIO,
		backend:         a.backend,
		ctx:             ctx,
		cancelSession:   cancel,
		id:              attachment.SessionID,
		cursor:          attachment.Cursor,
		client:          a.backend.Observer(attachment.SessionID, attachment.Cursor),
		lease:           attachment.Lease,
		historyCutoff:   attachment.HistoryCutoff,
		observedHistory: attachment.HistoryCutoff,
		warnings:        attachment.Warnings,
		reconciler:      newReconciler(),
		watch:           a.watch,
	}
	current.setDefaultWatch()
	current.inherited = slices.Clone(attachment.PendingInputIDs)
	if attachment.ActiveTurn != nil {
		current.turn = attachment.ActiveTurn.TurnID
		if attachment.ActiveTurn.AcpInputID != nil {
			current.inherited = append(current.inherited, *attachment.ActiveTurn.AcpInputID)
		}
	}
	for _, boundary := range attachment.OutputBoundaries {
		if len(boundary.LiveID) > maxReconciliationIDBytes {
			current.fail("Output identity exceeds reconciliation limit")
			break
		}
		current.boundaries[boundary.LiveID] = boundary.UTF8Bytes
		current.limitReconciliation()
		if current.observation == lost {
			break
		}
	}
	current.limitReconciliation()
	return current
}

func (s *session) setDefaultWatch() {
	if s.watch == nil {
		s.watch = s.client.StreamSubscribed
	}
}

func (s *session) stop() { s.cancelSession() }

func (s *session) start() {
	ready := make(chan struct{})
	s.ready = ready
	s.refreshResources(allResources)
	subscribed := sync.OnceFunc(func() { close(ready) })
	go s.watchStream(subscribed)
	go s.runLeaseHeartbeat()
}

func (s *session) watchStream(subscribed func()) {
	err := s.watch(s.ctx, func(event daemon.StreamEvent) error {
		s.mu.Lock()
		defer s.mu.Unlock()
		return s.consumeLocked(event)
	}, subscribed)
	if s.ctx.Err() == nil {
		s.handleStreamEnd(err)
	}
	// A load waits for this stream; a stream that failed before it was
	// accepted must answer that wait with the failure instead of nothing.
	subscribed()
}

func (s *session) handleStreamEnd(err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	streamErr, classified := errors.AsType[*daemon.StreamError](err)
	if err == nil || classified && streamErr.Kind == daemon.StreamTransient {
		s.disconnect("The session stream disconnected")
		return
	}
	s.fail(fmt.Sprintf("Session stream ended: %v", err))
}

func (s *session) runLeaseHeartbeat() {
	interval := time.Duration(s.lease.HeartbeatMs) * time.Millisecond
	if interval <= 0 {
		interval = 5 * time.Second
	}
	lease := time.Duration(s.lease.LeaseMs) * time.Millisecond
	renewed := time.Now()
	timer := time.NewTicker(interval)
	defer timer.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-timer.C:
			if !s.renewLeaseOnce(&renewed, lease) {
				return
			}
		}
	}
}

func (s *session) renewLeaseOnce(renewed *time.Time, lease time.Duration) bool {
	s.mu.Lock()
	done := s.observation == lost || s.ctx.Err() != nil
	s.mu.Unlock()
	if done {
		return false
	}
	err := s.backend.Renew(s.ctx, s.id)
	if err == nil {
		*renewed = time.Now()
		return true
	}
	api, refused := errors.AsType[*daemon.APIError](err)
	if (refused && api.Code == "attachment_lost") || time.Since(*renewed) >= lease {
		s.mu.Lock()
		s.disconnect("The attachment was lost")
		s.mu.Unlock()
		return false
	}
	return true
}

// A fresh capture can replace an idle observation only if the durable history
// still matches. Stop the old observer and heartbeat while the editor is away.
func (s *session) disconnect(message string) {
	if s.ctx.Err() != nil {
		return
	}
	if s.observation == observing && s.active == nil && s.queued == nil && !s.blocked() &&
		len(s.live) == 0 && len(s.boundaries) == 0 {
		s.observation = disconnected
		s.stop()
		s.io.note("session %s: %s while idle; the next prompt reattaches", s.id, message)
		return
	}
	s.fail(message + "; reload the session history")
}

func (s *session) prompt(message request, blocks []json.RawMessage) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation == disconnected {
		return false
	}
	if s.v2 {
		s.v2Prompt(message, blocks)
		return true
	}
	if name, ok := localCommand(blocks, mcpSignInPrompt); ok {
		effects, refusal := s.acceptAccount(message, signInActivity, name)
		s.runOrRefuse(message, effects, refusal)
		return true
	}
	if name, ok := localCommand(blocks, mcpSignOutPrompt); ok {
		effects, refusal := s.acceptAccount(message, signOutActivity, name)
		s.runOrRefuse(message, effects, refusal)
		return true
	}
	if isCompactPrompt(blocks) {
		effects, refusal := s.acceptCompact(message)
		s.runOrRefuse(message, effects, refusal)
		return true
	}
	effects, refusal := s.acceptPrompt(message, blocks)
	s.runOrRefuse(message, effects, refusal)
	return true
}

func (s *session) runOrRefuse(message request, effects []effect, refusal *rpcError) {
	if refusal != nil {
		s.io.respond(message.ID, nil, refusal)
		return
	}
	s.runEffects(effects)
}

func (s *session) admit(a *activity) {
	if a.key != "" && s.keyHistoryCutoff != 0 {
		go s.restoreInputKeys(a, s.keyHistoryCutoff)
		return
	}
	s.prepareInput(a)
}

func (s *session) prepareInput(a *activity) {
	if id, ok := s.acceptedKeys[a.key]; a.key != "" && ok {
		s.finishPending(a, map[string]string{"messageId": id}, nil)
		return
	}
	handle, err := s.backend.Prepare(s.id, a.blocks, a.key)
	if err != nil {
		s.runEffects(s.submitted(a, err))
		return
	}
	a.handle = handle
	s.runEffects([]effect{submitEffect{activity: a}})
}

func (s *session) cancelPrompt() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.cancelHeld()
	s.runEffects(s.cancel())
}

// cancelForClose keeps the attachment alive until the outstanding prompt has
// answered. Pending admission and daemon interrupts use the same state
// transitions as a session/cancel notification.
func (s *session) cancelForClose(ctx context.Context) error {
	s.mu.Lock()
	s.cancelHeld()
	s.runEffects(s.cancel())
	if s.active == nil {
		s.mu.Unlock()
		return nil
	}
	if s.closeWait == nil {
		s.closeWait = make(chan struct{})
	}
	done := s.closeWait
	s.mu.Unlock()
	select {
	case <-done:
		return nil
	case <-s.ctx.Done():
		return s.ctx.Err()
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *session) cancelInput(id string, a *activity) {
	go func() {
		receipt, err := s.backend.Cancel(s.ctx, s.id, id)
		s.mu.Lock()
		defer s.mu.Unlock()
		s.runEffects(s.cancelled(id, a, err, receipt))
	}()
}

func removeID(ids []string, id string) []string {
	return slices.DeleteFunc(ids, func(value string) bool { return value == id })
}

func (s *session) fail(message string) {
	s.runEffects(s.markLost(message))
}

func (s *session) compact(a *activity) {
	ctx, cancel := context.WithTimeout(s.ctx, 195*time.Second)
	defer cancel()
	result, err := s.backend.Compact(ctx, s.id)
	s.mu.Lock()
	defer s.mu.Unlock()
	enabled := s.compactionEnabled
	s.runEffects(s.completeCompact(a, result, err, s.id, enabled))
}

func (s *session) usageLocked(info *daemon.Usage) {
	generation, fetch := s.usage.add(info)
	if s.usage.window.phase == windowKnown {
		s.emitUsage(s.usage.take())
	}
	if fetch {
		s.runEffects([]effect{fetchWindowEffect{generation: generation}})
	}
}

func (s *session) fetchContextWindow(generation int) {
	ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
	defer cancel()
	window, err := s.client.ContextWindow(ctx)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ctx.Err() != nil {
		return
	}
	var tokens *int
	if err == nil {
		tokens = window
	}
	s.emitUsage(s.usage.resolve(tokens, generation))
}

func (s *session) emitUsage(pending []*daemon.Usage) {
	for _, info := range pending {
		s.update(usageOf(info, s.usage.window.tokens))
	}
}

func usageOf(info *daemon.Usage, window int) sdk.SessionUsageUpdate {
	update := sdk.SessionUsageUpdate{SessionUpdate: string(updateUsage), Size: int64(window), Used: usedTokens(info)}
	if window > 0 && update.Used > update.Size {
		update.Used = update.Size
	}
	if info.Spent != nil && info.Spent.Usd >= 0 {
		currency := currencyUSD
		if info.Spent.Basis == daemon.BasisCounted {
			currency = currencyCredits
		}
		update.Cost = &sdk.Cost{Amount: info.Spent.Usd, Currency: currency}
	}
	return update
}

func usedTokens(info *daemon.Usage) int64 {
	switch {
	case info.PromptTokens != nil && *info.PromptTokens >= 0:
		return *info.PromptTokens
	case info.TotalTokens != nil && *info.TotalTokens >= 0:
		return *info.TotalTokens
	case info.Size != nil && info.Size.Tokens >= 0:
		return info.Size.Tokens
	}
	return 0
}

func (s *session) compacted(event daemon.StreamEvent) {
	if !s.compactionEnabled || !event.Replayed && event.Sequence == 0 {
		return
	}
	update := sdk.SessionCompactionUpdate{SessionUpdate: string(updateCompaction), CompactionId: sdk.CompactionId(s.compactionID(event)), Status: sdk.CompactionStatusCompleted}
	if summary := strings.TrimSpace(event.Summary); summary != "" {
		const maxSummary = 128 * 1024
		if len(summary) > maxSummary {
			summary = boundedText(summary, maxSummary) + "\n[albedo: compaction summary truncated]"
		}
		update.Summary = sdk.PatchSet([]sdk.ContentBlock{sdk.TextBlock(summary)})
	}
	s.update(update)
}

func (s *session) runEffects(effects []effect) {
	for _, item := range effects {
		item.apply(s, s.io)
	}
	if s.observation == lost && len(s.held) > 0 {
		s.rejectHeld(s.failure)
	}
	s.releaseNotes()
}

func (s *session) announceAccepted(a *activity) {
	if s.v2 {
		s.v2Accepted(a)
	}
}

func (s *session) compactionID(event daemon.StreamEvent) string {
	if event.Replayed {
		if event.EntryID != "" {
			return "acp-compaction-entry-" + event.EntryID
		}
		return "acp-compaction-position-" + strconv.FormatInt(event.Position, 10)
	}
	id := "acp-compaction-"
	if s.cursor.Generation != "" {
		id += s.cursor.Generation + "-"
	}
	return id + strconv.FormatInt(event.Sequence, 10)
}

func (s *session) finishWithBarrier(item finishEffect) {
	wire := s.io.response(item.request.ID, item.result, item.failure)
	if s.v2 {
		a := item.activity
		if a.acknowledged {
			reason := "error"
			if result, ok := item.result.(sdk.PromptResponse); ok {
				reason = string(result.StopReason)
			}
			update := map[string]any{"sessionUpdate": "state_update", "state": "idle", "stopReason": reason}
			if reason == "error" {
				update["error"] = map[string]any{"code": -32603, "message": "The turn failed"}
			}
			wire = map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"sessionId": s.id, "update": update}}
		} else {
			failure := item.failure
			if failure == nil {
				failure = problem(-32800, "cancelled", "Prompt cancelled before insertion")
			}
			wire = s.io.response(item.request.ID, nil, failure)
			for _, id := range a.retries {
				s.io.respond(id, nil, failure)
			}
		}
	}
	s.writeFinal(item.activity, wire)
}

func (s *session) writeFinal(a *activity, wire map[string]any) {
	barrier, err := s.io.enqueue(wire, true)
	if err != nil {
		return
	}
	go func() {
		select {
		case <-barrier:
		case <-s.ctx.Done():
			return
		case <-s.io.writerDone():
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		s.runEffects(s.responseWritten(a))
		s.nextHeld()
		if s.closeWait != nil {
			close(s.closeWait)
			s.closeWait = nil
		}
	}()
}

func (s *session) submit(a *activity) {
	go func() {
		select {
		case <-s.ready:
		case <-s.ctx.Done():
			return
		}
		s.mu.Lock()
		eligible := s.observation != lost && s.active == a && a.phase == activityPending && s.ctx.Err() == nil
		s.mu.Unlock()
		if !eligible {
			return
		}
		err := s.backend.Submit(s.ctx, a.handle)
		s.mu.Lock()
		defer s.mu.Unlock()
		s.runEffects(s.submitted(a, err))
	}()
}

func (s *session) observe(event daemon.StreamEvent) {
	if s.ctx.Err() != nil || s.observation == lost || event.Replayed {
		return
	}
	if hasOversizedIdentity(event) {
		s.fail("Output identity exceeds reconciliation limit")
		return
	}
	defer s.limitReconciliation()
	if event.Type == daemon.EventReset {
		s.observeReset(event.Snapshot)
		return
	}
	if event.Sequence > 0 {
		s.cursor.Sequence = event.Sequence
	}
	if event.SnapshotOrigin {
		return
	}
	s.observedHistory = max(s.observedHistory, event.Position, event.Seq)
	if s.observeSessionEvent(event) || s.activeFinishing() {
		return
	}
	s.observeAdmissionAndMembership(event)
	if s.turn == "" || event.TurnID != "" && event.TurnID != s.turn {
		return
	}
	s.observeTurnEvent(event)
}

func hasOversizedIdentity(event daemon.StreamEvent) bool {
	return len(event.MessageID) > maxReconciliationIDBytes ||
		len(event.EntryID) > maxReconciliationIDBytes ||
		len(event.ProgressCallID) > maxReconciliationIDBytes
}

func (s *session) observeReset(snapshot *daemon.Session) {
	if s.reconcileReset(snapshot) {
		s.refreshResources(allResources)
		return
	}
	s.fail("The session stream reset; resume required")
}

func (s *session) activeFinishing() bool {
	return s.active != nil && s.active.phase == activityFinishing
}

func (s *session) observeAdmissionAndMembership(event daemon.StreamEvent) {
	if s.active != nil && s.active.handle != nil && event.OperationID == s.active.handle.ID() && event.Receipt != nil && event.Receipt.Admission == admissionAccepted {
		s.runEffects(s.admitted(s.active))
	}
	if event.Type == daemon.EventTurnMembership {
		s.runEffects(s.turnMembership(event.TurnID, event.SubmissionIDs))
	}
}

func (s *session) observeSessionEvent(event daemon.StreamEvent) bool {
	if event.Type == daemon.EventInvalidate && event.Invalidation != nil {
		s.invalidateResources(*event.Invalidation)
		return true
	}
	if event.Type == daemon.EventUsage {
		s.usageLocked(event.Usage)
		return true
	}
	if event.Type == daemon.EventCompacted {
		s.compacted(event)
		return true
	}
	if event.Type == daemon.EventNote && event.Origin == "daemon" {
		s.notice(event.Text, fmt.Sprintf("acp-notice-%d", event.Sequence))
		return true
	}
	return false
}

// notice tells the editor `text` the daemon says, such as that one of its MCP
// servers did not start: as a notice when the editor presents them, else as
// agent text under `id`, which ACP allows when a notice cannot be sent, held
// while a turn runs so it never joins the reply.
func (s *session) notice(text, id string) {
	if strings.TrimSpace(text) == "" {
		return
	}
	if !s.notices && (s.active != nil || s.blocked()) {
		s.holdNote(heldNote{id: id, text: text})
		return
	}
	s.sendNotice(id, text)
}

// sendNotice queues a notice the editor may miss: an editor that stops
// reading loses the oldest, then hears how many it lost, and never ends the
// adapter. The text is a whole message, so v2 never needs to remember its id.
func (s *session) sendNotice(id, text string) {
	s.io.sendNotice(func(dropped int) []any {
		var messages []any
		if dropped > 0 {
			messages = s.noticeMessages(id+"-dropped", fmt.Sprintf("albedo dropped %d notices the editor had not read.", dropped))
		}
		return append(messages, s.noticeMessages(id, text)...)
	})
}

func (s *session) noticeMessages(id, text string) []any {
	if s.notices {
		return []any{s.updateMessage(noticeUpdate{Kind: updateNotice, Severity: "info", Title: text})}
	}
	var messages []any
	if s.v2 {
		messages = append(messages, s.updateMessage(startedMessage(updateAgentChunk, id)))
	}
	return append(messages, s.updateMessage(chunkOf(updateAgentChunk, id, text)))
}

type heldNote struct{ id, text string }

const maxHeldNotes = 16

// holdNote keeps a note until the turn ends, once per text, dropping the
// oldest past maxHeldNotes.
func (s *session) holdNote(note heldNote) {
	if slices.ContainsFunc(s.heldNotes, func(held heldNote) bool { return held.text == note.text }) {
		return
	}
	if len(s.heldNotes) == maxHeldNotes {
		s.heldNotes = slices.Delete(s.heldNotes, 0, 1)
		s.droppedNotes++
	}
	s.heldNotes = append(s.heldNotes, note)
}

// releaseNotes sends the held notes once no turn or prompt is running.
func (s *session) releaseNotes() {
	if len(s.heldNotes) == 0 || s.active != nil || s.blocked() {
		return
	}
	if s.droppedNotes > 0 {
		s.sendNotice(s.heldNotes[0].id+"-dropped", fmt.Sprintf("albedo dropped %d earlier notes it held during the turn.", s.droppedNotes))
	}
	for _, note := range s.heldNotes {
		s.sendNotice(note.id, note.text)
	}
	s.heldNotes, s.droppedNotes = nil, 0
}

// announceWarnings tells the editor what preparing the session warned about
// when the attach replaced its MCP servers, before any live update: the
// stream starts after the attach, so it never carries them.
func (s *session) announceWarnings() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.announceWarningsLocked()
}

func (s *session) announceWarningsLocked() {
	for i, warning := range s.warnings {
		if warning = strings.TrimSpace(warning); warning != "" {
			s.notice("Warning: "+warning, fmt.Sprintf("acp-attach-notice-%d-%d", s.cursor.Sequence, i))
		}
	}
	s.warnings = nil
}

func (s *session) observeTurnEvent(event daemon.StreamEvent) {
	switch event.Type {
	case daemon.EventText, daemon.EventThinking:
		s.observeLiveText(event)
	case daemon.EventMessage:
		s.durableMessage(event)
	case daemon.EventToolProgress:
		s.observeToolProgress(event.Progress)
	case daemon.EventTool:
		if event.ProgressCallID == "" || !settled(event.ToolStatus) {
			s.fail("Missing durable tool outcome")
			return
		}
		s.finishTool(event)
	case daemon.EventError:
		reason := event.Code
		if reason == "" {
			reason = "turn_failed"
		}
		s.failure = problem(-32603, reason, event.Text)
	case daemon.EventRetry:
		s.failure = nil
	case daemon.EventCommitted:
		s.observeCommitted(event)
	case daemon.EventTurnCompleted:
		s.observeTurnCompleted(event)
	case daemon.EventReset, daemon.EventInterrupted, daemon.EventUser, daemon.EventTurnMembership,
		daemon.EventNote, daemon.EventCompacted, daemon.EventUsage, daemon.EventKernel,
		daemon.EventGlances, daemon.EventInvalidate, daemon.EventShellCommand, daemon.EventSideQuestion:
	}
}

func (s *session) observeLiveText(event daemon.StreamEvent) {
	if event.EntryID != "" {
		s.durableMessage(event)
		return
	}
	s.live[event.MessageID] = appendPrefix(s.live[event.MessageID], event.Text)
	if len(s.withheld) > 0 {
		s.withheld[event.MessageID] = true
		return
	}
	kind := updateAgentChunk
	if event.Type == daemon.EventThinking {
		kind = updateThoughtChunk
	}
	s.chunk(kind, event.MessageID, event.Text)
}

func (s *session) observeToolProgress(progress *daemon.ToolProgress) {
	if progress == nil {
		return
	}
	id := progress.CallID
	switch s.tools[id] {
	case toolUnseen:
		title := ""
		if progress.Title != nil {
			title = *progress.Title
		}
		s.announceTool(id, progress.Name, title)
	case toolAnnounced:
		s.update(progressedTool(id))
	case toolCompleted:
	}
}

func (s *session) observeCommitted(event daemon.StreamEvent) {
	for _, id := range event.ReplacesLiveIDs {
		delete(s.live, id)
		delete(s.boundaries, id)
		delete(s.withheld, id)
	}
	if event.ReplacesAllLive {
		clear(s.live)
		clear(s.boundaries)
		clear(s.withheld)
	}
}

func (s *session) observeTurnCompleted(event daemon.StreamEvent) {
	if s.v2 && s.active == nil && s.turn == event.TurnID && s.turn != "" {
		reason := "end_turn"
		switch event.Outcome {
		case daemon.OutcomeInterrupted:
			reason = "cancelled"
		case daemon.OutcomeFailed:
			reason = "error"
		case daemon.OutcomeCompleted:
		}
		s.v2State("idle", reason)
	}
	s.runEffects(s.turnCompleted(event.TurnID, event.SubmissionIDs, event.Outcome))
	s.nextHeld()
}

const admissionAccepted = "accepted"

// subscribeTimeout bounds how long session/load waits for its event stream to
// be accepted. A stream that neither subscribes nor fails would otherwise leave
// the request unanswered for as long as the editor stays connected.
const subscribeTimeout = 30 * time.Second
