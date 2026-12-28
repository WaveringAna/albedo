package acp

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	sdk "github.com/coder/acp-go-sdk"
)

func (a *adapter) list(message request) {
	if a.v2 {
		var p struct {
			Archived *string `json:"archived"`
		}
		if json.Unmarshal(message.Params, &p) != nil || p.Archived != nil && *p.Archived != "exclude" && *p.Archived != "include" {
			a.respond(message.ID, nil, invalidParams("Unsupported archive filter"))
			return
		}
	}
	var params sdk.ListSessionsRequest
	if decodeParams(message.Params, &params) != nil || params.Cwd != nil && !filepath.IsAbs(*params.Cwd) {
		a.respond(message.ID, nil, invalidParams("cwd must be absolute"))
		return
	}
	if err := a.connectBackend(); err != nil {
		a.respond(message.ID, nil, err)
		return
	}
	page, err := a.backend.List(a.ctx, params.Cwd, params.Cursor)
	if err != nil {
		a.respond(message.ID, nil, err)
		return
	}
	summaries := sdk.ListSessionsResponse{Sessions: []sdk.SessionInfo{}}
	for _, row := range page.Items {
		summaries.Sessions = append(summaries.Sessions, sdk.SessionInfo{SessionId: sdk.SessionId(row.ID), Cwd: row.Workspace, Title: &row.Name, UpdatedAt: row.ActivityAt})
	}
	summaries.NextCursor = page.Next
	a.respond(message.ID, summaries, nil)
}

func (s *session) consumeLocked(event daemon.StreamEvent) error {
	if s.observation != buffering {
		s.observe(event)
		return nil
	}
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	if event.Type == daemon.EventReset {
		s.failBufferingLocked(uncertain("Session stream reset during load"))
		return s.bufferFailure
	}
	//nolint:musttag // daemon.StreamEvent is an internal event struct serialized only to bound in-memory buffer size
	encoded, err := json.Marshal(event)
	if err != nil {
		s.failBufferingLocked(err)
		return err
	}
	if s.bufferedBytes+len(encoded)+1 > maxUnsent {
		s.failBufferingLocked(problem(-32603, "load_buffer_overflow", "Live events exceeded 4 MiB during load"))
		return s.bufferFailure
	}
	s.bufferedBytes += len(encoded) + 1
	s.buffered = append(s.buffered, event)
	return nil
}

func (s *session) failBufferingLocked(err error) {
	if s.bufferFailure == nil {
		s.bufferFailure = err
	}
	if s.replayCancel != nil {
		s.replayCancel()
	}
}

func (s *session) load(message request) (failure error) {
	ctx, cancel := context.WithCancel(s.ctx)
	s.mu.Lock()
	s.replayCancel = cancel
	if s.bufferFailure != nil {
		cancel()
	}
	s.mu.Unlock()
	defer func() {
		cancel()
		s.mu.Lock()
		if s.bufferFailure != nil {
			failure = s.bufferFailure
		}
		s.mu.Unlock()
	}()

	timer := time.NewTimer(subscribeTimeout)
	defer timer.Stop()
	select {
	case <-s.ready:
	case <-timer.C:
		return problem(-32603, "session_stream_unavailable", "The session stream did not start; resume the session")
	case <-ctx.Done():
		return ctx.Err()
	}
	s.mu.Lock()
	lost, failure := s.observation == lost, s.failure
	s.mu.Unlock()
	if lost {
		if failure == nil {
			failure = uncertain(resumeForPrompt)
		}
		return failure
	}
	if err := s.replayHistory(ctx); err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	if err := s.finishV2LoadLocked(ctx); err != nil {
		return err
	}
	s.io.respond(message.ID, s.configResult(configOptions(s.settings)), nil)
	s.announceWarningsLocked()
	return s.drainBufferedLocked()
}

func (s *session) replayHistory(ctx context.Context) error {
	cursor := daemon.ACPHistoryCursor{Done: s.historyCutoff == 0 || s.v2 && !s.replayV2}
	for !cursor.Done {
		events, next, err := s.backend.History(ctx, s.id, cursor, s.historyCutoff)
		if err != nil {
			return err
		}
		if !validHistoryProgress(cursor, next, s.historyCutoff) {
			return errors.New("invalid history replay progress")
		}
		if s.v2 {
			s.rememberV2UserInputs(events)
		}
		if err = s.replayPage(ctx, events); err != nil {
			return err
		}
		cursor = next
	}
	return nil
}

func validHistoryProgress(cursor, next daemon.ACPHistoryCursor, cutoff int64) bool {
	if next.Position < cursor.Position || next.Position > cutoff {
		return false
	}
	return next.Done || (next.Token != "" && next.Token != cursor.Token)
}

func (s *session) rememberV2UserInputs(events []daemon.StreamEvent) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, event := range events {
		if event.Type == daemon.EventUser {
			s.rememberInput(event.OperationID)
		}
	}
}

func (s *session) finishV2LoadLocked(ctx context.Context) error {
	if !s.v2 {
		return nil
	}
	if s.replayV2 {
		s.update(map[string]any{"sessionUpdate": "replay_complete"})
	}
	info, err := s.client.GetSession(ctx)
	if err != nil {
		return err
	}
	s.publishTitle(info.Title)
	state := "idle"
	if s.turn != "" || len(s.inherited) > 0 {
		state = "running"
	}
	s.v2State(state, "")
	return nil
}

func (s *session) replay(event daemon.StreamEvent) error {
	if err := s.replayEventBody(event); err != nil {
		return err
	}
	s.limitReconciliation()
	if s.observation == lost {
		return s.failure
	}
	return s.io.writerFailure()
}

func (s *session) replayEventBody(event daemon.StreamEvent) error {
	switch event.Type {
	case daemon.EventUser:
		s.replayUserEvent(event)
	case daemon.EventMessage, daemon.EventText:
		s.chunk(updateAgentChunk, event.EntryID, event.Text)
	case daemon.EventThinking:
		s.chunk(updateThoughtChunk, event.EntryID, event.Text)
	case daemon.EventUsage:
		s.usageLocked(event.Usage)
	case daemon.EventCompacted:
		s.compacted(event)
	case daemon.EventTool:
		return s.replayToolEvent(event)
	case daemon.EventReset, daemon.EventRetry, daemon.EventError, daemon.EventInterrupted,
		daemon.EventTurnMembership, daemon.EventTurnCompleted, daemon.EventNote,
		daemon.EventToolProgress, daemon.EventKernel, daemon.EventGlances,
		daemon.EventInvalidate, daemon.EventCommitted, daemon.EventShellCommand, daemon.EventSideQuestion:
	}
	return nil
}

func (s *session) replayUserEvent(event daemon.StreamEvent) {
	if !event.Source.FromPerson() {
		return
	}
	id := event.EntryID
	if s.v2 && event.OperationID != "" {
		id = event.OperationID
	}
	s.chunk(updateUserChunk, id, event.Text)
}

func (s *session) replayToolEvent(event daemon.StreamEvent) error {
	if event.ProgressCallID == "" || !settled(event.ToolStatus) {
		return errors.New("invalid history tool identity or outcome")
	}
	s.finishTool(event)
	if s.turn == "" || event.TurnID != s.turn {
		delete(s.tools, event.ProgressCallID)
	}
	return nil
}

func (s *session) replayPage(ctx context.Context, events []daemon.StreamEvent) error {
	for _, event := range events {
		if err := s.replayEvent(ctx, event); err != nil {
			return err
		}
	}
	return nil
}

func (s *session) replayEvent(ctx context.Context, event daemon.StreamEvent) error {
	if s.v2 { // Pieces from one retained entry are consecutive.
		s.mu.Lock()
		clear(s.seenMessages)
		s.mu.Unlock()
	}
	for {
		piece := nextReplayPiece(&event)
		if err := s.replayPieceLocked(piece); err != nil {
			return err
		}
		if err := s.io.awaitReplayFlush(ctx); err != nil {
			return err
		}
		if event.Text == "" {
			return nil
		}
	}
}

func nextReplayPiece(event *daemon.StreamEvent) daemon.StreamEvent {
	piece := *event
	if event.Type == daemon.EventUser || event.Type == daemon.EventMessage || event.Type == daemon.EventText || event.Type == daemon.EventThinking {
		piece.Text = boundedText(event.Text, 128*1024)
		event.Text = event.Text[len(piece.Text):]
		return piece
	}
	event.Text = ""
	return piece
}

func (s *session) replayPieceLocked(piece daemon.StreamEvent) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	return s.replay(piece)
}

func (out *sessionIO) awaitReplayFlush(ctx context.Context) error {
	select {
	case <-out.writer.flush():
		return nil
	case <-out.writer.done:
		return errors.Join(errors.New("stdout writer stopped during load"), out.writer.failure())
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *session) pauseObservation() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != lost && s.observation != disconnected {
		s.observation = buffering
	}
}

func (s *session) resumeObservation() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.drainBufferedLocked(); err != nil {
		s.fail(err.Error())
	}
}

func (s *session) drainBufferedLocked() error {
	if s.observation == lost || s.observation == disconnected {
		return nil
	}
	s.observation = observing
	defer func() {
		s.buffered = nil
		s.bufferedBytes = 0
	}()
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	for _, event := range s.buffered {
		s.observe(event)
	}
	s.refreshResources(0)
	return nil
}

// forInput runs in the session's ordered request queue. An idle editor may
// retain its stdio connection across a daemon restart without issuing a load.
func (a *adapter) forInput(id string) (*session, error) {
	prior := a.attached(id)
	if prior == nil {
		return nil, noSession(id)
	}
	if !prior.isDisconnected() {
		return prior, nil
	}
	return a.reconnectIdleSession(id, prior)
}

func (s *session) isDisconnected() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.observation == disconnected
}

func (a *adapter) reconnectIdleSession(id string, prior *session) (*session, error) {
	// Catalog is a recoverable read: it rediscovers the daemon before the
	// attachment mutation, which must go to the current endpoint exactly once.
	catalog, err := a.backend.Catalog(a.ctx)
	if err != nil {
		return nil, err
	}
	installed := false
	var current *session
	defer func() {
		if !installed {
			a.cleanupFailedReconnect(id, current)
		}
	}()
	attachment, err := a.backend.Resume(a.ctx, id, prior.cwd, prior.servers)
	if err != nil {
		return nil, err
	}
	if !idleAttachmentMatchesPrior(id, attachment, prior) {
		return nil, uncertain("Session history changed while disconnected; load the thread from the editor's history")
	}
	settings, err := a.backend.Refresh(a.ctx, id, catalog)
	if err != nil {
		return nil, err
	}
	current = a.buildReconnectedSession(attachment, prior, settings)
	current.start()
	if err := awaitReady(a.ctx, current.ready, uncertain("The session stream did not reconnect; load the thread from the editor's history")); err != nil {
		return nil, err
	}
	if err := current.finishReconnect(); err != nil {
		return nil, err
	}
	a.mu.Lock()
	a.sessions[id] = current
	a.mu.Unlock()
	installed = true
	return current, nil
}

func (a *adapter) cleanupFailedReconnect(id string, current *session) {
	if current != nil {
		current.stop()
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = a.backend.Release(ctx, id)
}

func idleAttachmentMatchesPrior(id string, attachment protocol.ACPAttachment, prior *session) bool {
	return attachment.SessionID == id &&
		attachment.HistoryCutoff == prior.observedHistory &&
		attachment.ActiveTurn == nil &&
		len(attachment.PendingInputIDs) == 0 &&
		len(attachment.OutputBoundaries) == 0
}

func (a *adapter) buildReconnectedSession(attachment protocol.ACPAttachment, prior *session, settings app.ACPSettings) *session {
	current := a.newSession(attachment)
	current.restoreReconnect(prior, settings, a.watch == nil)
	return current
}

func (s *session) restoreReconnect(prior *session, settings app.ACPSettings, waitForBatch bool) {
	s.cwd, s.servers = prior.cwd, prior.servers
	s.settings = settings
	s.compactionEnabled = prior.compactionEnabled
	s.notices = prior.notices
	s.planUpdates = prior.planUpdates
	s.v2 = prior.v2
	s.acceptedKeys = prior.acceptedKeys
	s.keyHistoryCutoff = prior.keyHistoryCutoff
	s.pauseObservation()
	// Wait for a complete initial batch so a reset or protocol error is
	// observed before this replacement can accept a mutation.
	if waitForBatch {
		s.watch = s.client.StreamReady
	}
}

func awaitReady(ctx context.Context, ready <-chan struct{}, timeoutErr error) error {
	timer := time.NewTimer(subscribeTimeout)
	defer timer.Stop()
	select {
	case <-ready:
		return nil
	case <-timer.C:
		return timeoutErr
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *session) finishReconnect() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation == lost {
		return s.failure
	}
	s.announceWarningsLocked()
	if err := s.drainBufferedLocked(); err != nil {
		return err
	}
	if s.observation == lost {
		return s.failure
	}
	s.update(configChanged(configOptions(s.settings)))
	return nil
}

type reconciler struct {
	live       map[string]*streamedPrefix
	boundaries map[string]int64
	withheld   map[string]bool
	durable    map[string]bool
	tools      map[string]toolState
}

func newReconciler() reconciler {
	return reconciler{
		live:       map[string]*streamedPrefix{},
		boundaries: map[string]int64{},
		withheld:   map[string]bool{},
		durable:    map[string]bool{},
		tools:      map[string]toolState{},
	}
}

const (
	maxReconciliationEntries = 4096
	maxReconciliationIDBytes = 1024
)

type streamedPrefix struct {
	digest hash.Hash
	bytes  int
}

func appendPrefix(prefix *streamedPrefix, text string) *streamedPrefix {
	if prefix == nil {
		prefix = &streamedPrefix{digest: sha256.New()}
	}
	_, _ = prefix.digest.Write([]byte(text))
	prefix.bytes += len(text)
	return prefix
}

type toolState uint8

const (
	toolUnseen toolState = iota
	toolAnnounced
	toolCompleted
)

func settled(status string) bool {
	return sdk.ToolCallStatus(status) == sdk.ToolCallStatusCompleted || sdk.ToolCallStatus(status) == sdk.ToolCallStatusFailed
}

func (s *session) chunk(kind updateKind, id, text string) {
	if text == "" {
		return
	}
	if s.v2 {
		if s.seenMessages == nil {
			s.seenMessages = make(map[string]bool)
		}
		if !s.seenMessages[id] {
			s.seenMessages[id] = true
			s.update(startedMessage(kind, id))
		}
	}
	s.sendChunk(kind, id, text)
}

// startedMessage opens message id in v2, which sends a message before its
// chunks.
func startedMessage(kind updateKind, id string) map[string]any {
	return map[string]any{"sessionUpdate": strings.TrimSuffix(string(kind), "_chunk"), "messageId": id, "content": []any{}}
}

func (s *session) sendChunk(kind updateKind, id, text string) {
	s.io.sendText(textChunk{SessionID: s.id, Chunk: chunkOf(kind, id, text)})
}

func (s *session) announceTool(id, name, title string) {
	if id == "" || len(id) > maxReconciliationIDBytes {
		s.fail("Missing tool progress identity")
		return
	}
	if s.tools[id] != toolUnseen {
		return
	}
	if title == "" {
		title = name
	}
	s.tools[id] = toolAnnounced
	s.update(announcedTool(id, title, name))
}

func (s *session) finishTool(event daemon.StreamEvent) {
	if s.tools[event.ProgressCallID] == toolCompleted {
		return
	}
	s.announceTool(event.ProgressCallID, event.ToolName, "")
	if s.observation == lost {
		return
	}
	s.tools[event.ProgressCallID] = toolCompleted
	s.update(toolDisplay(event))
}

func (s *session) update(update any) {
	if s.v2 {
		switch u := update.(type) {
		case toolCall:
			update = s.v2Tool(u)
		case configOptionsUpdate:
			update = map[string]any{"sessionUpdate": updateConfigChange, "configOptions": s.wireOptions(u.Options)}
		case sdk.SessionAvailableCommandsUpdate:
			commands := make([]map[string]any, 0, len(u.AvailableCommands))
			for _, c := range u.AvailableCommands {
				// Local commands have no durable user-message receipt.
				if c.Name == compactCommand || c.Name == mcpSignInCommand || c.Name == mcpSignOutCommand {
					continue
				}
				commands = append(commands, map[string]any{"type": "command", "name": c.Name, "description": c.Description})
			}
			update = map[string]any{"sessionUpdate": updateCommands, "availableCommands": commands}
		}
	}
	s.io.send(s.updateMessage(update))
}

func (s *session) updateMessage(update any) map[string]any {
	return map[string]any{"jsonrpc": "2.0", "method": sdk.ClientMethodSessionUpdate, "params": map[string]any{"sessionId": s.id, "update": update}}
}

func (s *session) durableMessage(event daemon.StreamEvent) {
	id := durableMessageID(event)
	if id == "" {
		s.fail("Missing durable message identity")
		return
	}
	if s.durable[id] {
		return
	}
	offset := 0
	var unsent strings.Builder
	for _, liveID := range event.ReplacesLiveIDs {
		nextOffset, ok := s.reconcileReplacedLive(event.Text, liveID, offset, &unsent)
		if !ok {
			return
		}
		offset = nextOffset
	}
	s.durable[id] = true
	kind := updateAgentChunk
	if event.Type == daemon.EventThinking {
		kind = updateThoughtChunk
	}
	unsent.WriteString(event.Text[offset:])
	s.chunk(kind, id, unsent.String())
	s.deleteLiveEntries(event.ReplacesLiveIDs)
}

func durableMessageID(event daemon.StreamEvent) string {
	if event.MessageID != "" {
		return event.MessageID
	}
	return event.EntryID
}

func (s *session) reconcileReplacedLive(text, liveID string, offset int, unsent *strings.Builder) (int, bool) {
	start := offset
	boundary, hasBoundary := s.boundaries[liveID]
	prefix, hasLive := s.live[liveID]
	if !hasBoundary && !hasLive {
		s.fail("Durable replacement names unknown live output")
		return 0, false
	}
	if boundary < 0 || boundary > int64(len(text)-offset) {
		s.fail("Invalid output boundary")
		return 0, false
	}
	offset += int(boundary)
	if !utf8.ValidString(text[offset:]) {
		s.fail("Invalid output boundary")
		return 0, false
	}
	if hasLive {
		nextOffset, ok := s.matchStreamedPrefix(text, offset, prefix)
		if !ok {
			return 0, false
		}
		offset = nextOffset
	}
	if s.withheld[liveID] {
		unsent.WriteString(text[start:offset])
	}
	return offset, true
}

func (s *session) matchStreamedPrefix(text string, offset int, prefix *streamedPrefix) (int, bool) {
	if prefix.bytes > len(text)-offset {
		s.fail("Durable text does not extend streamed output")
		return 0, false
	}
	sum := sha256.Sum256([]byte(text[offset : offset+prefix.bytes]))
	if !bytes.Equal(sum[:], prefix.digest.Sum(nil)) {
		s.fail("Durable text does not extend streamed output")
		return 0, false
	}
	return offset + prefix.bytes, true
}

func (s *session) deleteLiveEntries(liveIDs []string) {
	for _, liveID := range liveIDs {
		delete(s.live, liveID)
		delete(s.boundaries, liveID)
		delete(s.withheld, liveID)
	}
}

func (s *session) reconcileReset(snapshot *daemon.Session) bool {
	if snapshot == nil || snapshot.Cursor == nil || *snapshot.Cursor != s.cursor {
		return false
	}
	if s.turn != "" && (snapshot.Status.RunID == nil || *snapshot.Status.RunID != s.turn) {
		return false
	}
	expected := map[string]int64{}
	for id, prefix := range s.live {
		expected[id] = int64(prefix.bytes) + s.boundaries[id]
	}
	for id, boundary := range s.boundaries {
		if _, exists := expected[id]; !exists {
			expected[id] = boundary
		}
	}
	outputs := snapshot.OutputBoundaries()
	if len(outputs) != len(expected) {
		return false
	}
	for _, output := range outputs {
		count, exists := expected[output.LiveID]
		if !exists || count != output.UTF8Bytes {
			return false
		}
	}
	return true
}

func (s *session) clearReconciliation() {
	clear(s.seenMessages)
	clear(s.live)
	clear(s.boundaries)
	clear(s.withheld)
	clear(s.tools)
	clear(s.durable)
}

func (s *session) limitReconciliation() {
	if s.observation != lost && len(s.seenMessages)+len(s.live)+len(s.boundaries)+len(s.withheld)+len(s.tools)+len(s.durable) > maxReconciliationEntries {
		s.fail("Output reconciliation exceeds its identity limit; resume required")
	}
}

func initializeV2(version string) any {
	marker := struct{}{}
	return map[string]any{
		"protocolVersion": 2,
		"info":            initialize(version).AgentInfo,
		"capabilities": map[string]any{"session": map[string]any{
			"prompt": map[string]any{"image": marker, "embeddedContext": marker},
			"mcp":    map[string]any{"stdio": marker, "http": marker},
			"delete": marker,
		}},
	}
}

func v2Setup(message request) (bool, error) {
	var p struct {
		ReplayFrom *struct {
			Type string `json:"type"`
		} `json:"replayFrom"`
		AdditionalDirectories []string        `json:"additionalDirectories"`
		SystemPrompt          json.RawMessage `json:"systemPrompt"`
	}
	if err := json.Unmarshal(message.Params, &p); err != nil {
		return false, invalidParams(err.Error())
	}
	for _, dir := range p.AdditionalDirectories {
		if !filepath.IsAbs(dir) {
			return false, invalidParams("Additional directories must be absolute")
		}
	}
	if len(p.SystemPrompt) > 0 && string(p.SystemPrompt) != "null" {
		return false, invalidParams("System prompt overrides are unavailable")
	}
	if p.ReplayFrom != nil && p.ReplayFrom.Type != "start" {
		return false, invalidParams("Unsupported replay cursor")
	}
	return p.ReplayFrom != nil, nil
}

type v2Option struct {
	ID       settingID       `json:"configId"`
	Name     string          `json:"name"`
	Type     string          `json:"type"`
	Current  string          `json:"currentValue"`
	Category settingCategory `json:"category"`
	Choices  []choice        `json:"options"`
}

func (s *session) wireOptions(opts []option) any {
	if !s.v2 {
		return opts
	}
	out := make([]v2Option, 0, len(opts))
	for _, o := range opts {
		out = append(out, v2Option{ID: o.ID, Name: o.Name, Type: o.Type, Current: o.Current, Choices: o.Choices, Category: o.Category})
	}
	return out
}

func (s *session) configResult(opts []option) any {
	return map[string]any{"configOptions": s.wireOptions(opts)}
}

func (s *session) v2State(state, reason string) {
	u := map[string]any{"sessionUpdate": "state_update", "state": state}
	if reason != "" {
		u["stopReason"] = reason
	}
	s.update(u)
}

// The timestamp prefix remains a fresh UUIDv7. Its random field identifies the
// client's key within the session, including after the adapter replays history.
func keySuffix(session, key string) string {
	h := sha256.Sum256([]byte(session + "\x00" + key))
	h[0] = h[0]&15 | 0x70
	h[2] = h[2]&63 | 0x80
	return fmt.Sprintf("%x-%x-%x", h[:2], h[2:4], h[4:10])
}

func (s *session) rememberInput(id string) {
	if len(id) != 36 {
		return
	}
	if s.acceptedKeys == nil {
		s.acceptedKeys = make(map[string]string)
	}
	s.acceptedKeys[id[14:]] = id
}

func (s *session) v2Prompt(message request, blocks []json.RawMessage) {
	if refusal := s.promptRefusal(); refusal != nil {
		s.io.respond(message.ID, nil, refusal)
		return
	}
	var p struct {
		IdempotencyKey json.RawMessage   `json:"idempotencyKey"`
		Prompt         []json.RawMessage `json:"prompt"`
	}
	if err := json.Unmarshal(message.Params, &p); err != nil {
		s.io.respond(message.ID, nil, invalidParams(err.Error()))
		return
	}
	key := ""
	if p.IdempotencyKey != nil && string(p.IdempotencyKey) != "null" {
		if json.Unmarshal(p.IdempotencyKey, &key) != nil || key == "" || utf8.RuneCountInString(key) > 255 {
			s.io.respond(message.ID, nil, invalidParams("idempotencyKey must contain 1 to 255 characters"))
			return
		}
		key = keySuffix(s.id, key)
		if id, ok := s.acceptedKeys[key]; ok {
			s.io.respond(message.ID, map[string]string{"messageId": id}, nil)
			return
		}
		for _, a := range append([]*activity{s.active}, s.held...) {
			if a != nil && a.key == key {
				a.retries = append(a.retries, message.ID)
				return
			}
		}
	}
	a := &activity{request: message, blocks: blocks, key: key, original: p.Prompt}
	if s.active != nil || s.blocked() {
		s.held = append(s.held, a)
		return
	}
	s.active = a
	s.admit(a)
}

func (s *session) v2Accepted(a *activity) {
	if a.acknowledged {
		return
	}
	a.acknowledged = true
	id := a.handle.ID()
	if a.key != "" {
		s.rememberInput(id)
	}
	s.update(map[string]any{"sessionUpdate": "user_message", "messageId": id, "content": a.original})
	s.io.respond(a.request.ID, map[string]string{"messageId": id}, nil)
	for _, r := range a.retries {
		s.io.respond(r, map[string]string{"messageId": id}, nil)
	}
	a.retries = nil
	s.v2State("running", "")
}

// Only a keyed request after a resume without replay needs this scan. Keep
// the stdio reader free to dispatch cancellation and other sessions' work.
func (s *session) restoreInputKeys(a *activity, cutoff int64) {
	ids, err := s.client.ACPInputIDs(s.ctx, cutoff)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active != a || a.phase != activityPending || s.ctx.Err() != nil {
		return
	}
	if err != nil {
		s.finishPending(a, nil, err)
		return
	}
	for _, id := range ids {
		s.rememberInput(id)
	}
	s.keyHistoryCutoff = 0
	if a.cancelRequested {
		s.finishPending(a, nil, problem(-32800, "cancelled", "Prompt cancelled before insertion"))
		return
	}
	s.prepareInput(a)
}

// A retained duplicate or a failed lookup completes the request without a turn.
func (s *session) finishPending(a *activity, result any, failure error) {
	a.phase = activityFinishing
	for _, id := range a.retries {
		s.io.respond(id, result, failure)
	}
	s.writeFinal(a, s.io.response(a.request.ID, result, failure))
}

func (s *session) cancelHeld() {
	s.rejectHeld(problem(-32800, "cancelled", "Prompt cancelled before insertion"))
}

func (s *session) rejectHeld(err error) {
	for _, a := range s.held {
		s.io.respond(a.request.ID, nil, err)
		for _, id := range a.retries {
			s.io.respond(id, nil, err)
		}
	}
	s.held = nil
}

func (s *session) nextHeld() {
	if len(s.held) == 0 || s.active != nil || s.blocked() || s.observation != observing {
		return
	}
	a := s.held[0]
	s.held[0] = nil
	s.held = s.held[1:]
	s.active = a
	s.admit(a)
}

func (s *session) v2Tool(u toolCall) toolCall {
	u.Kind = updateToolStatus
	absolute := func(path string) string {
		if filepath.IsAbs(path) {
			return path
		}
		return filepath.Join(s.cwd, path)
	}
	for i, location := range u.Locations {
		u.Locations[i].Path = absolute(location.Path)
	}
	for i, block := range u.Content {
		diff, ok := block.(diffBlock)
		if !ok {
			continue
		}
		operation := "modify"
		if diff.OldText == nil {
			operation = "add"
		}
		change := map[string]string{"operation": operation, "path": absolute(diff.Path), "fileType": "text"}
		u.Content[i] = map[string]any{"type": "diff", "changes": []map[string]string{change}}
	}
	return u
}

type updateKind string

const (
	updateUserChunk    updateKind = "user_message_chunk"
	updateAgentChunk   updateKind = "agent_message_chunk"
	updateThoughtChunk updateKind = "agent_thought_chunk"
	updateToolCall     updateKind = "tool_call"
	updateToolStatus   updateKind = "tool_call_update"
	updateConfigChange updateKind = "config_option_update"
	updateCommands     updateKind = "available_commands_update"
	updatePlan         updateKind = "plan"
	updateSessionInfo  updateKind = "session_info_update"
	updateUsage        updateKind = "usage_update"
	updateCompaction   updateKind = "compaction_update"
	updateNotice       updateKind = "notice"
)

func (k updateKind) coalesces() bool {
	return k == updateAgentChunk || k == updateThoughtChunk
}

func textContent(text string) sdk.ContentBlockText {
	return sdk.ContentBlockText{Type: "text", Text: text}
}

type contentChunk struct {
	Kind      updateKind           `json:"sessionUpdate"`
	MessageID string               `json:"messageId,omitempty"`
	Content   sdk.ContentBlockText `json:"content"`
}

func chunkOf(kind updateKind, messageID, text string) contentChunk {
	return contentChunk{Kind: kind, MessageID: messageID, Content: textContent(text)}
}

// noticeUpdate is ACP's live notice for the user, which is not history.
type noticeUpdate struct {
	Kind     updateKind `json:"sessionUpdate"`
	Severity string     `json:"severity"`
	Title    string     `json:"title"`
}

type configOptionsUpdate struct {
	Kind    updateKind `json:"sessionUpdate"`
	Options []option   `json:"configOptions"`
}

func configChanged(options []option) configOptionsUpdate {
	return configOptionsUpdate{Kind: updateConfigChange, Options: options}
}

const (
	currencyUSD     = "USD"
	currencyCredits = "credits"
)

var evidenceKinds = map[string]sdk.ToolKind{
	"edit":   sdk.ToolKindEdit,
	"read":   sdk.ToolKindRead,
	"search": sdk.ToolKindSearch,
	"run":    sdk.ToolKindExecute,
	"web":    sdk.ToolKindFetch,
}

func wrappedText(text string) sdk.ToolCallContent {
	return sdk.ToolContent(sdk.TextBlock(text))
}

type diffBlock struct {
	Type    string  `json:"type"`
	Path    string  `json:"path"`
	OldText *string `json:"oldText"`
	NewText string  `json:"newText"`
}

type toolCall struct {
	Kind      updateKind             `json:"sessionUpdate"`
	ID        string                 `json:"toolCallId"`
	Title     string                 `json:"title,omitempty"`
	Name      string                 `json:"name,omitempty"`
	ToolKind  sdk.ToolKind           `json:"kind,omitempty"`
	Status    sdk.ToolCallStatus     `json:"status,omitempty"`
	RawInput  any                    `json:"rawInput,omitempty"`
	RawOutput map[string]string      `json:"rawOutput,omitempty"`
	Content   []any                  `json:"content,omitempty"`
	Locations []sdk.ToolCallLocation `json:"locations,omitempty"`
}

func announcedTool(id, title, name string) toolCall {
	return toolCall{Kind: updateToolCall, ID: id, Title: title, Name: name, ToolKind: sdk.ToolKindOther, Status: sdk.ToolCallStatusInProgress}
}

func progressedTool(id string) toolCall {
	return toolCall{Kind: updateToolStatus, ID: id, Status: sdk.ToolCallStatusInProgress}
}
