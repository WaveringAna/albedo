package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

type fakeBackend struct {
	Backend

	written   chan []byte
	submitted chan string
	ack       chan struct{}
	cancelled chan string
	receipt   protocol.InputCancellation
}

func (f *fakeBackend) Catalog(context.Context) (app.ACPSettings, error) {
	return app.ACPSettings{
		Efforts: map[string][]string{},
		Windows: map[string][]int{},
		Effort:  app.EffortInherit,
	}, nil
}

func (f *fakeBackend) Refresh(_ context.Context, _ string, settings app.ACPSettings) (app.ACPSettings, error) {
	return settings, nil
}

func (f *fakeBackend) Settings(ctx context.Context, _ string) (app.ACPSettings, error) {
	return f.Catalog(ctx)
}

func (f *fakeBackend) SetCompactionStrategy(context.Context, string, *string) error {
	return nil
}

func (f *fakeBackend) Prepare(id string, blocks []json.RawMessage, key string) (*daemon.OperationHandle, error) {
	return daemon.NewACPInput(id, "token", blocks, key)
}

func (f *fakeBackend) Submit(ctx context.Context, handle *daemon.OperationHandle) error {
	f.submitted <- handle.ID()
	select {
	case <-f.ack:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (f *fakeBackend) Cancel(_ context.Context, _, id string) (protocol.InputCancellation, error) {
	f.cancelled <- id
	return f.receipt, nil
}

func testSession(t *testing.T) (*session, *fakeBackend) {
	t.Helper()
	_, s, backend := testAdapterSession(t)
	return s, backend
}

func testAdapterSession(t *testing.T) (*adapter, *session, *fakeBackend) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	backend := &fakeBackend{written: make(chan []byte, 64), submitted: make(chan string, 8), ack: make(chan struct{}), cancelled: make(chan string, 8), receipt: protocol.InputCancellation{Result: "cancelled"}}
	a := &adapter{ctx: ctx, cancel: cancel, backend: backend, writer: newWriter(capturedWriter{backend.written})}
	ready := make(chan struct{})
	close(ready)
	s := &session{io: &a.sessionIO, backend: backend, ctx: ctx, cancelSession: cancel, id: "session", ready: ready, reconciler: newReconciler()}
	go a.writer.run(ctx)
	return a, s, backend
}

func receive(t *testing.T, ch <-chan string) string {
	t.Helper()
	select {
	case id := <-ch:
		return id
	case <-time.After(30 * time.Second):
		t.Fatal("operation did not arrive")
		return ""
	}
}

func TestCancelBeforeAckAndSuccessor(t *testing.T) {
	s, backend := testSession(t)
	s.prompt(request{ID: json.RawMessage("1")}, []json.RawMessage{})
	first := receive(t, backend.submitted)
	s.cancelPrompt()
	s.prompt(request{ID: json.RawMessage("2")}, []json.RawMessage{})
	select {
	case <-backend.cancelled:
		t.Fatal("cancelled before admission known")
	default:
	}
	close(backend.ack)
	if id := receive(t, backend.cancelled); id != first {
		t.Fatal("cancel identity changed")
	}
	second := receive(t, backend.submitted)
	if first == second {
		t.Fatal("successor reused identity")
	}
}

func TestCancelHeldSuccessorAndReset(t *testing.T) {
	s, backend := testSession(t)
	s.prompt(request{ID: json.RawMessage("1")}, []json.RawMessage{})
	receive(t, backend.submitted)
	s.cancelPrompt()
	s.prompt(request{ID: json.RawMessage("2")}, []json.RawMessage{})
	s.cancelPrompt()
	s.mu.Lock()
	if s.queued != nil {
		t.Fatal("held successor survived cancel")
	}
	s.observe(daemon.StreamEvent{Type: daemon.EventReset})
	if s.observation != lost {
		t.Fatal("reset did not block admission")
	}
	s.mu.Unlock()
	close(backend.ack)
}

func TestCompletionWinsCancelReceipt(t *testing.T) {
	s, backend := testSession(t)
	backend.receipt = protocol.InputCancellation{Result: "not_pending", Input: protocol.Input{Turn: &protocol.Turn{State: "completed"}}}
	s.prompt(request{ID: json.RawMessage("1")}, []json.RawMessage{})
	receive(t, backend.submitted)
	close(backend.ack)
	s.cancelPrompt()
	receive(t, backend.cancelled)
	select {
	case data := <-backend.written:
		t.Fatalf("answered before the stream finished the turn: %s", data)
	case <-time.After(200 * time.Millisecond):
	}
	s.mu.Lock()
	id := s.active.handle.ID()
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnMembership, TurnID: "turn", SubmissionIDs: []string{id}})
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnCompleted, TurnID: "turn", Outcome: daemon.OutcomeCompleted, SubmissionIDs: []string{id}})
	s.mu.Unlock()
	select {
	case data := <-backend.written:
		if !bytes.Contains(data, []byte(`"stopReason":"end_turn"`)) {
			t.Fatalf("completion did not win: %s", data)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("missing completion response")
	}
}

type capturedWriter struct{ written chan []byte }

func (w capturedWriter) Write(data []byte) (int, error) {
	w.written <- bytes.Clone(data)
	return len(data), nil
}

func TestResetAtExactCursorDoesNotReplaySnapshot(t *testing.T) {
	s, _ := testSession(t)
	s.cursor = protocol.Cursor{Generation: "generation", Sequence: 42}
	snapshot := &daemon.Session{Cursor: &protocol.Cursor{Generation: "generation", Sequence: 42}}
	s.observe(daemon.StreamEvent{Type: daemon.EventReset, Snapshot: snapshot, SnapshotOrigin: true})
	if s.observation == lost {
		t.Fatal("exact cursor reset lost observation")
	}
	snapshot.Cursor.Sequence++
	s.observe(daemon.StreamEvent{Type: daemon.EventReset, Snapshot: snapshot, SnapshotOrigin: true})
	if s.observation != lost {
		t.Fatal("gapped snapshot was silently accepted")
	}
}

func TestMembershipConfirmsAdmissionBeforeHTTPAck(t *testing.T) {
	s, backend := testSession(t)
	backend.receipt.Result = "interrupt_requested"
	s.prompt(request{ID: json.RawMessage("1")}, []json.RawMessage{})
	id := receive(t, backend.submitted)
	s.cancelPrompt()
	s.mu.Lock()
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnMembership, TurnID: "turn", SubmissionIDs: []string{id}})
	s.mu.Unlock()
	if cancelled := receive(t, backend.cancelled); cancelled != id {
		t.Fatal("cancellation changed identity")
	}
	s.mu.Lock()
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnCompleted, TurnID: "turn", Outcome: daemon.OutcomeInterrupted, SubmissionIDs: []string{id}})
	s.mu.Unlock()
	select {
	case data := <-backend.written:
		if !bytes.Contains(data, []byte(`"stopReason":"cancelled"`)) {
			t.Fatalf("wrong stop reason: %s", data)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("cancelled turn waited for HTTP acknowledgement")
	}
}

func TestLargePrefixAndTurnRetirement(t *testing.T) {
	s, _ := testSession(t)
	s.io.writer = newWriter(io.Discard)
	go s.io.writer.run(s.ctx)
	piece := strings.Repeat("雪", 128*1024)
	s.turn = "turn"
	for range 20 {
		s.observe(daemon.StreamEvent{Type: daemon.EventText, TurnID: "turn", MessageID: "live", Text: piece})
		<-s.io.writer.flush()
	}
	if s.observation == lost || s.live["live"].bytes != 20*len(piece) {
		t.Fatal("large prefix lost")
	}
	s.observe(daemon.StreamEvent{Type: daemon.EventMessage, TurnID: "turn", EntryID: "durable", Text: strings.Repeat(piece, 20) + "tail", ReplacesLiveIDs: []string{"live"}})
	if s.observation == lost {
		t.Fatal("matching digest rejected")
	}
	s.observe(daemon.StreamEvent{Type: daemon.EventTool, TurnID: "turn", ProgressCallID: "tool", ToolStatus: "completed"})
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnCompleted, TurnID: "turn", Outcome: daemon.OutcomeCompleted})
	if len(s.live)+len(s.tools)+len(s.durable)+len(s.boundaries)+len(s.withheld) != 0 {
		t.Fatal("finished turn retained reconciliation state")
	}
}

func TestReconciliationLimitFailsWithoutRetainingState(t *testing.T) {
	s, _ := testSession(t)
	s.io.writer = newWriter(io.Discard)
	go s.io.writer.run(s.ctx)
	s.turn = "turn"
	for i := range maxReconciliationEntries + 1 {
		s.observe(daemon.StreamEvent{Type: daemon.EventToolProgress, TurnID: "turn", Progress: &daemon.ToolProgress{CallID: fmt.Sprintf("call-%d", i), Name: "python"}})
	}
	if s.observation != lost || len(s.tools) != 0 {
		t.Fatal("identity limit did not quarantine and release state")
	}
}

type modelBackend struct {
	*fakeBackend

	set chan string
}

func (m modelBackend) SetModel(_ context.Context, _, model string) error {
	m.set <- model
	return nil
}

func TestModelChangeAfterQueuedResponseIsNotBusy(t *testing.T) {
	a, s, backend := testAdapterSession(t)
	models := modelBackend{backend, make(chan string, 1)}
	s.backend = models
	a.sessions = map[string]*session{s.id: s}
	s.settings = app.ACPSettings{Model: "first/a", Models: []string{"first/a", "second/b"}}
	s.turn = "turn"
	s.active = &activity{request: request{ID: json.RawMessage("1")}, phase: activityFinishing}
	a.setConfigOption(request{ID: json.RawMessage("2"), Params: json.RawMessage(`{"sessionId":"session","configId":"model","value":"second/b"}`)})
	if got := receive(t, models.set); got != "second/b" {
		t.Fatalf("model change sent %q", got)
	}
	s.active.phase = activityRunning
	a.setConfigOption(request{ID: json.RawMessage("3"), Params: json.RawMessage(`{"sessionId":"session","configId":"model","value":"first/a"}`)})
	select {
	case got := <-models.set:
		t.Fatalf("changed the model of a running turn to %q", got)
	default:
	}
}

func writtenUpdates(t *testing.T, s *session, backend *fakeBackend) []map[string]any {
	t.Helper()
	decode := func(data []byte) map[string]any {
		var message map[string]any
		if err := json.Unmarshal(data, &message); err != nil {
			t.Fatal(err)
		}
		return message
	}
	var messages []map[string]any
	select {
	case data := <-backend.written:
		messages = append(messages, decode(data))
	case <-time.After(30 * time.Second):
		t.Fatal("no writer output")
	}
	<-s.io.writer.flush()
	for len(backend.written) > 0 {
		messages = append(messages, decode(<-backend.written))
	}
	return messages
}

func updateOf(t *testing.T, message map[string]any) map[string]any {
	t.Helper()
	if message["method"] != "session/update" {
		t.Fatalf("not a session update: %v", message)
	}
	params, ok := message["params"].(map[string]any)
	if !ok {
		t.Fatalf("no params: %v", message)
	}
	update, ok := params["update"].(map[string]any)
	if !ok {
		t.Fatalf("no update: %v", message)
	}
	return update
}

func TestClientCompactionCapability(t *testing.T) {
	for _, test := range []struct {
		params string
		want   bool
	}{
		{`{}`, false},
		{`{"clientCapabilities":{}}`, false},
		{`{"clientCapabilities":{"session":{}}}`, false},
		{`{"clientCapabilities":{"session":{"compaction":null}}}`, false},
		{`{"clientCapabilities":{"session":{"compaction":{}}}}`, true},
	} {
		if got := decodeClientCapabilities(json.RawMessage(test.params)).compaction; got != test.want {
			t.Errorf("capability %s = %v, want %v", test.params, got, test.want)
		}
	}
}

func TestUsageUpdateCarriesTokensWindowAndCost(t *testing.T) {
	s, backend := testSession(t)
	s.usage.window.phase = windowKnown
	s.usage.window.tokens = 200000
	prompt, total := int64(53000), int64(55000)
	s.usageLocked(&daemon.Usage{
		PromptTokens: &prompt,
		TotalTokens:  &total,
		Spent:        &daemon.Cost{Usd: 0.045, Basis: daemon.BasisCharged},
	})
	messages := writtenUpdates(t, s, backend)
	if len(messages) != 1 {
		t.Fatalf("messages: %d", len(messages))
	}
	update := updateOf(t, messages[0])
	if update["sessionUpdate"] != "usage_update" || update["used"] != float64(prompt) || update["size"] != float64(200000) {
		t.Fatalf("usage update: %v", update)
	}
	cost, ok := update["cost"].(map[string]any)
	if !ok || cost["amount"] != 0.045 || cost["currency"] != "USD" {
		t.Fatalf("cost: %v", update["cost"])
	}
}

func TestUsageUpdateUsesCreditsForCountedCost(t *testing.T) {
	s, backend := testSession(t)
	s.usage.window.phase = windowKnown
	s.usage.window.tokens = 4096
	s.usageLocked(&daemon.Usage{Spent: &daemon.Cost{Usd: 12, Basis: daemon.BasisCounted}})
	update := updateOf(t, writtenUpdates(t, s, backend)[0])
	cost, ok := update["cost"].(map[string]any)
	if !ok || cost["currency"] != "credits" {
		t.Fatalf("cost: %v", update["cost"])
	}
}

func TestCompactionUpdateNeedsClientCapability(t *testing.T) {
	s, backend := testSession(t)
	s.compacted(daemon.StreamEvent{Type: daemon.EventCompacted, Sequence: 7, Summary: "kept"})
	<-s.io.writer.flush()
	if len(backend.written) != 0 || decodeClientCapabilities(json.RawMessage(`{}`)).compaction {
		t.Fatal("compaction update sent without capability")
	}

	s, backend = testSession(t)
	s.compactionEnabled = true
	s.compacted(daemon.StreamEvent{Type: daemon.EventCompacted, Sequence: 9, Summary: " kept "})
	update := updateOf(t, writtenUpdates(t, s, backend)[0])
	if update["sessionUpdate"] != "compaction_update" || update["status"] != "completed" || update["compactionId"] != "acp-compaction-9" {
		t.Fatalf("compaction update: %v", update)
	}
	summary, ok := update["summary"].([]any)
	if !ok || len(summary) != 1 {
		t.Fatalf("summary: %v", update["summary"])
	}
	block, ok := summary[0].(map[string]any)
	if !ok || block["text"] != "kept" || block["type"] != "text" {
		t.Fatalf("summary block: %v", summary[0])
	}
}

func TestLoadReplaysCompactionBoundaryWithADurableID(t *testing.T) {
	s, backend := testSession(t)
	s.compactionEnabled = true
	if err := s.replay(daemon.StreamEvent{
		Type: daemon.EventCompacted, EntryID: "compaction-entry", Position: 7,
		Summary: "kept context", Replayed: true,
	}); err != nil {
		t.Fatal(err)
	}
	update := updateOf(t, writtenUpdates(t, s, backend)[0])
	if update["sessionUpdate"] != "compaction_update" || update["status"] != "completed" {
		t.Fatalf("replayed compaction update: %v", update)
	}
	if update["compactionId"] != "acp-compaction-entry-compaction-entry" {
		t.Fatalf("replayed compaction id: %v", update["compactionId"])
	}
}

func TestCompactionIDIncludesDaemonGeneration(t *testing.T) {
	s, backend := testSession(t)
	s.compactionEnabled = true
	s.cursor.Generation = "generation-two"
	s.compacted(daemon.StreamEvent{Type: daemon.EventCompacted, Sequence: 9, Summary: "kept"})
	update := updateOf(t, writtenUpdates(t, s, backend)[0])
	if update["compactionId"] != "acp-compaction-generation-two-9" {
		t.Fatalf("compaction id: %v", update["compactionId"])
	}
}

type compactBackend struct {
	*fakeBackend

	result daemon.CompactionResult
	called chan string
	gate   chan struct{}
}

func (b *compactBackend) Compact(_ context.Context, id string) (daemon.CompactionResult, error) {
	b.called <- id
	if b.gate != nil {
		<-b.gate
	}
	return b.result, nil
}

func TestUnchangedCompactionAcknowledgesThePrompt(t *testing.T) {
	s, backend := testSession(t)
	b := &compactBackend{fakeBackend: backend, result: daemon.CompactionResult{State: "unchanged"}, called: make(chan string, 1)}
	s.backend = b
	s.prompt(request{ID: json.RawMessage("8")}, []json.RawMessage{json.RawMessage(`{"type":"text","text":"/compact"}`)})
	<-b.called
	message := writtenUpdates(t, s, backend)[0]
	result, ok := message["result"].(map[string]any)
	if !ok || result["stopReason"] != "end_turn" {
		t.Fatalf("unchanged compaction should be acknowledged: %v", message)
	}
}

func TestFailedCompactionIsReportedInTheTurn(t *testing.T) {
	s, backend := testSession(t)
	s.compactionEnabled = true
	b := &compactBackend{fakeBackend: backend, result: daemon.CompactionResult{State: "failed", Failure: &protocol.SafeReason{Detail: "no conversation history to compact"}}, called: make(chan string, 1)}
	s.backend = b
	s.prompt(request{ID: json.RawMessage("9")}, []json.RawMessage{json.RawMessage(`{"type":"text","text":"/compact"}`)})
	<-b.called
	messages := writtenUpdates(t, s, backend)
	// The writer can deliver failed updates before enqueueing the response.
	if len(messages) == 0 || messages[len(messages)-1]["method"] == "session/update" {
		messages = append(messages, readResponse(t, backend.written, 9))
	}
	last := messages[len(messages)-1]
	result, ok := last["result"].(map[string]any)
	if !ok || result["stopReason"] != "end_turn" {
		t.Fatalf("failed compaction should still end the turn: %v", last)
	}
	found := false
	for _, message := range messages {
		if message["method"] != "session/update" {
			continue
		}
		update := updateOf(t, message)
		if update["sessionUpdate"] == "compaction_update" && update["status"] == "failed" {
			found = true
		}
	}
	if !found {
		t.Fatalf("no failed compaction update: %v", messages)
	}
}

func TestFailedCompactionNeedsCapabilityForUpdate(t *testing.T) {
	s, backend := testSession(t)
	b := &compactBackend{fakeBackend: backend, result: daemon.CompactionResult{State: "failed", Failure: &protocol.SafeReason{Detail: "no conversation history to compact"}}, called: make(chan string, 1)}
	s.backend = b
	s.prompt(request{ID: json.RawMessage("11")}, []json.RawMessage{json.RawMessage(`{"type":"text","text":"/compact"}`)})
	<-b.called
	messages := writtenUpdates(t, s, backend)
	for _, message := range messages {
		if message["method"] != "session/update" {
			continue
		}
		update := updateOf(t, message)
		if update["sessionUpdate"] == "compaction_update" {
			t.Fatalf("compaction update sent without capability: %v", update)
		}
	}
}

func TestCancelAnswersAPendingCompaction(t *testing.T) {
	s, backend := testSession(t)
	b := &compactBackend{fakeBackend: backend, result: daemon.CompactionResult{State: "compacted"}, called: make(chan string, 1), gate: make(chan struct{})}
	s.backend = b
	s.prompt(request{ID: json.RawMessage("10")}, []json.RawMessage{json.RawMessage(`{"type":"text","text":"/compact"}`)})
	<-b.called
	s.cancelPrompt()
	close(b.gate)
	message := writtenUpdates(t, s, backend)[0]
	result, ok := message["result"].(map[string]any)
	if !ok || result["stopReason"] != "cancelled" {
		t.Fatalf("cancel should answer /compact: %v", message)
	}
}

// /mcp-sign-in signs in to the editor's HTTP server it names, or with no name
// to the only one that needs a sign-in; it never picks a stdio server, one
// the editor gave its credentials, or one albedo does not sign in to here,
// whose answer says why, and with no name and anything but one server
// needing a sign-in it starts none.
func TestMCPSignInPicksTheNamedServerOrTheOnlyOneNeedingIt(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		states := []string{"stdio", "editor", "none", "needs_sign_in", "signed_in", "unavailable"}
		count := rapid.IntRange(0, 4).Draw(t, "count")
		servers := make([]protocol.ACPMCPServerState, count)
		for i := range servers {
			state := rapid.SampledFrom(states).Draw(t, "state")
			server := protocol.ACPMCPServerState{Name: string(rune('a' + i)), Kind: "http"}
			switch state {
			case "stdio":
				server.Kind = "stdio"
			case "editor":
			case "unavailable":
				server.Auth = &protocol.ACPMCPServerAuth{State: state, Reason: new("albedo signs in to a plain-http server only on this machine")}
			default:
				server.Auth = &protocol.ACPMCPServerAuth{State: state}
			}
			servers[i] = server
		}
		name := rapid.SampledFrom([]string{"", "a", "b", "z"}).Draw(t, "name")
		chosen, answer := signInTarget(servers, name)
		needing := slices.IndexFunc(servers, func(s protocol.ACPMCPServerState) bool {
			return s.Auth != nil && s.Auth.State == "needs_sign_in"
		})
		switch {
		case chosen != nil && answer != "":
			t.Fatalf("both a server and an answer: %v %q", chosen, answer)
		case chosen == nil && answer == "":
			t.Fatal("neither a server nor an answer")
		case chosen != nil && (chosen.Auth == nil || chosen.Auth.State == "unavailable"):
			t.Fatalf("chose %q, which does not sign in through albedo", chosen.Name)
		case chosen == nil && name != "" && slices.ContainsFunc(servers, func(s protocol.ACPMCPServerState) bool {
			return s.Name == name && s.Auth != nil && s.Auth.State == "unavailable"
		}) && !strings.Contains(answer, "only on this machine"):
			t.Fatalf("asked for %q, which albedo does not sign in to here, and answered %q", name, answer)
		case chosen != nil && name != "" && chosen.Name != name:
			t.Fatalf("asked for %q, chose %q", name, chosen.Name)
		case chosen != nil && name == "" && (chosen.Auth.State != "needs_sign_in" || countNeeding(servers) != 1):
			t.Fatalf("chose %q without a name among %v", chosen.Name, servers)
		case chosen == nil && name == "" && countNeeding(servers) == 1:
			t.Fatalf("did not choose %q, the only server needing a sign-in", servers[needing].Name)
		}
	})
}

func countNeeding(servers []protocol.ACPMCPServerState) int {
	count := 0
	for _, server := range servers {
		if server.Auth != nil && server.Auth.State == "needs_sign_in" {
			count++
		}
	}
	return count
}

// The editor hears /mcp-sign-in among the adapter's commands. Running it
// starts the daemon's sign-in for the editor's server that needs one, by the
// session and the server's name, and answers as agent text with the
// authorization URL, the server's origin and its issuer, without a turn and
// without sending the daemon the server's URL or the editor its header value.
// With nothing needing a sign-in, it says so.
func TestMCPSignInAnswersWithTheAuthorizationLink(t *testing.T) {
	d := newFakeDaemon(t)
	issuer := "https://auth.example"
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "needs_sign_in", "issuer": issuer, "reason": "the server asks you to sign in", "workspace": workspace, "stored": false}, "availability": map[string]any{"state": "unavailable", "kind": "sign_in", "reason": "the server asks you to sign in"}},
	}
	e := startEditor(t, d.start())
	e.initialize()
	url := "https://docs.example/mcp?tenant=" + strings.Repeat("a", 2048-len("https://docs.example/mcp?tenant="))
	server := map[string]any{"type": "http", "name": "docs", "url": url, "headers": []any{map[string]any{"name": "X-Editor-Secret", "value": "editor-header-secret"}}}
	session := e.result(e.request("session/new", map[string]any{"cwd": workspace, "mcpServers": []any{server}}))["sessionId"].(string)
	e.waitFor("the sign-in command", func(message map[string]any) bool {
		params, _ := message["params"].(map[string]any)
		update, _ := params["update"].(map[string]any)
		commands, _ := update["availableCommands"].([]any)
		return slices.ContainsFunc(commands, func(command any) bool {
			fields, _ := command.(map[string]any)
			return fields["name"] == mcpSignInCommand
		})
	})

	if reason := e.stopReason(e.response(e.prompt(session, "/mcp-sign-in"))); reason != "end_turn" {
		t.Fatalf("stop reason %q", reason)
	}
	answer := e.chunks(session, "agent_message_chunk")
	for _, want := range []string{"https://auth.example/authorize?client_id=albedo", "https://docs.example", issuer, "for workspace " + workspace} {
		if !strings.Contains(answer, want) {
			t.Fatalf("the answer %q lacks %q", answer, want)
		}
	}
	d.mu.Lock()
	logins := slices.Clone(d.logins)
	requests := slices.Clone(d.requests)
	d.mu.Unlock()
	if len(logins) != 1 || logins[0]["server"] != "docs" || logins[0]["flow"] != "browser" || !slices.ContainsFunc(requests, func(request string) bool {
		return strings.HasPrefix(request, "PUT /sessions/"+session+"/acp-mcp-sign-ins/")
	}) {
		t.Fatalf("logins %v after %q", logins, requests)
	}
	inputs := slices.ContainsFunc(requests, func(request string) bool { return strings.Contains(request, "/inputs/") })
	if inputs {
		t.Fatal("the sign-in ran a turn")
	}
	e.mu.Lock()
	sent, err := json.Marshal(e.messages)
	e.mu.Unlock()
	if err != nil || strings.Contains(string(sent), "editor-header-secret") {
		t.Fatalf("the editor was sent its header value: %v", err)
	}

	d.mu.Lock()
	d.editorServers = nil
	d.mu.Unlock()
	if reason := e.stopReason(e.response(e.prompt(session, "/mcp-sign-in"))); reason != "end_turn" {
		t.Fatalf("stop reason %q", reason)
	}
	if !strings.Contains(e.chunks(session, "agent_message_chunk"), "No MCP server from the editor needs a sign-in.") {
		t.Fatalf("nothing said that no server needs a sign-in")
	}
}

// /mcp-sign-in takes its server after any whitespace and only as the whole
// prompt: a longer word that starts with the command is an ordinary prompt.
func TestMCPSignInReadsTheServerAfterAnyWhitespace(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		name := rapid.StringMatching(`[A-Za-z0-9_-]{0,64}`).Draw(t, "name")
		gap := rapid.SliceOfN(rapid.SampledFrom([]rune{' ', '\t', '\n', '\r', '\v', '\f'}), 1, 4).Draw(t, "gap")
		trailing := rapid.SliceOfN(rapid.SampledFrom([]rune{' ', '\t', '\n'}), 0, 2).Draw(t, "trailing")
		block, _ := json.Marshal(map[string]string{"type": "text", "text": mcpSignInPrompt + string(gap) + name + string(trailing)})
		if got, ok := localCommand([]json.RawMessage{block}, mcpSignInPrompt); !ok || got != name {
			t.Fatalf("read %q, %v from %s", got, ok, block)
		}
		joined, _ := json.Marshal(map[string]string{"type": "text", "text": mcpSignInPrompt + "x" + name})
		if _, ok := localCommand([]json.RawMessage{joined}, mcpSignInPrompt); ok {
			t.Fatalf("read a command from %s", joined)
		}
	})
}

// A failed sign-in answers with a sentence of albedo's own, which a refusal's
// code may choose: neither the daemon's detail nor a Go error, either of
// which may carry a URL, reaches the editor.
func TestMCPSignInFailuresNeverShowTheirDetail(t *testing.T) {
	d := newFakeDaemon(t)
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "needs_sign_in", "issuer": nil, "reason": nil, "workspace": workspace, "stored": false}, "availability": map[string]any{"state": "unknown", "kind": nil, "reason": nil}},
	}
	serverURL := "https://docs.example/mcp?tenant=hidden"
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	for _, refusal := range []struct {
		code, answer string
		status       int
	}{
		{"editor_mcp_server_unknown", `MCP server "docs" is not one this editor supplied.`, http.StatusNotFound},
		{"overlay_reattach_required", "albedo lost this session's MCP servers in a restart", http.StatusConflict},
		{"", `albedo could not start the sign-in for MCP server "docs"`, 0},
	} {
		d.mu.Lock()
		d.signIn = func(w http.ResponseWriter, _ *http.Request) bool {
			if refusal.status == 0 {
				connection, _, err := w.(http.Hijacker).Hijack()
				if err == nil {
					_ = connection.Close()
				}
				return true
			}
			testwire.WriteProblem(w, refusal.status, refusal.code, "nothing serves "+serverURL)
			return true
		}
		d.mu.Unlock()
		before := len(e.chunks(session, "agent_message_chunk"))
		if reason := e.stopReason(e.response(e.prompt(session, "/mcp-sign-in docs"))); reason != "end_turn" {
			t.Fatalf("stop reason %q", reason)
		}
		answer := e.chunks(session, "agent_message_chunk")[before:]
		if !strings.Contains(answer, refusal.answer) || strings.Contains(answer, "tenant") || strings.Contains(answer, "127.0.0.1") {
			t.Fatalf("%s answered %q", refusal.code, answer)
		}
	}
}

// A sign-in the daemon ended as it started, as a refused client
// registration does, is answered with the daemon's reason, never an empty
// link.
func TestMCPSignInThatCouldNotStartSaysWhy(t *testing.T) {
	d := newFakeDaemon(t)
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "needs_sign_in", "issuer": nil, "reason": nil, "workspace": workspace, "stored": false}, "availability": map[string]any{"state": "unknown", "kind": nil, "reason": nil}},
	}
	reason := "client registration was refused (invalid_client_metadata)"
	d.signIn = func(w http.ResponseWriter, r *http.Request) bool {
		id := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
		w.Header().Set("ETag", `"login-failed"`)
		writeJSON(w, 201, map[string]any{"id": id, "provider": "mcp-editor:https://docs.example", "url": nil, "expires_at": "2026-10-04T00:00:00Z", "state": "failed", "instructions": nil, "progress": "", "accounts": []any{}, "failure": map[string]any{"code": "failed", "detail": reason}})
		return true
	}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	if stop := e.stopReason(e.response(e.prompt(session, "/mcp-sign-in docs"))); stop != "end_turn" {
		t.Fatalf("stop reason %q", stop)
	}
	answer := e.chunks(session, "agent_message_chunk")
	if !strings.Contains(answer, reason) || strings.Contains(answer, "Open this link") {
		t.Fatalf("a sign-in that could not start answered %q", answer)
	}
}

// /mcp-sign-in is the session's activity, as /compact is: while it runs a
// prompt is refused and /compact waits for it, session/cancel stops its
// request and answers it cancelled with nothing else, and session/close waits
// for that answer, after which nothing reaches the editor for the session.
func TestMCPSignInRunsAsTheSessionsActivity(t *testing.T) {
	d := newFakeDaemon(t)
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "needs_sign_in", "issuer": nil, "reason": nil, "workspace": workspace, "stored": false}, "availability": map[string]any{"state": "unknown", "kind": nil, "reason": nil}},
	}
	entered, stopped := make(chan struct{}, 1), make(chan struct{}, 1)
	release := make(chan struct{})
	d.signIn = func(_ http.ResponseWriter, r *http.Request) bool {
		entered <- struct{}{}
		select {
		case <-release:
			return false
		case <-r.Context().Done():
			stopped <- struct{}{}
			return true
		}
	}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	// The session's commands and plan arrive on their own, the plan last;
	// what the sign-ins send is counted after them.
	e.waitFor("the session's plan", func(message map[string]any) bool {
		params, _ := message["params"].(map[string]any)
		update, _ := params["update"].(map[string]any)
		return params["sessionId"] == session && update["sessionUpdate"] == "plan"
	})
	await := func(signal <-chan struct{}, what string) {
		t.Helper()
		select {
		case <-signal:
		case <-time.After(10 * time.Second):
			t.Fatalf("the sign-in never %s", what)
		}
	}

	signIn := e.prompt(session, "/mcp-sign-in")
	await(entered, "started")
	e.refusal(e.response(e.prompt(session, "while signing in")), -32602, "busy")
	compact := e.prompt(session, "/compact")
	close(release)
	if reason := e.stopReason(e.response(signIn)); reason != "end_turn" {
		t.Fatalf("the sign-in answered %q", reason)
	}
	e.response(compact)
	if e.answerIndex(compact) < e.answerIndex(signIn) {
		t.Fatal("/compact ran before the sign-in it waited for was answered")
	}

	release = make(chan struct{})
	before := len(e.updates(session))
	cancelled := e.prompt(session, "/mcp-sign-in docs")
	await(entered, "started")
	e.notify("session/cancel", map[string]any{"sessionId": session})
	await(stopped, "stopped")
	if reason := e.stopReason(e.response(cancelled)); reason != "cancelled" {
		t.Fatalf("the cancelled sign-in answered %q", reason)
	}

	closing := e.prompt(session, "/mcp-sign-in docs")
	await(entered, "started")
	closed := e.send("session/close", map[string]any{"sessionId": session})
	await(stopped, "stopped")
	if reason := e.stopReason(e.response(closing)); reason != "cancelled" {
		t.Fatalf("the sign-in the close stopped answered %q", reason)
	}
	e.result(e.response(closed))
	if e.answerIndex(closed) < e.answerIndex(closing) {
		t.Fatal("the close answered before the sign-in it stopped")
	}
	if updates := e.updates(session)[before:]; len(updates) != 0 {
		t.Fatalf("a stopped sign-in told the editor %v", updates)
	}
}

// answerIndex is where the response to id stands among the messages.
func (e *fakeEditor) answerIndex(id float64) int {
	e.mu.Lock()
	defer e.mu.Unlock()
	return slices.IndexFunc(e.messages, func(message map[string]any) bool {
		return message["id"] == id && message["method"] == nil
	})
}

// /mcp-sign-out <server> drops the sign-in the editor's server uses, by the
// session and the server's name, and says which workspace lost it. Without a
// name it asks for one, and a refusal answers with albedo's own sentence.
func TestMCPSignOutDropsTheWorkspacesSignIn(t *testing.T) {
	d := newFakeDaemon(t)
	d.editorServers = []any{
		map[string]any{"name": "docs", "kind": "http", "origin": "https://docs.example", "auth": map[string]any{"state": "signed_in", "issuer": nil, "reason": nil, "workspace": workspace, "stored": true}, "availability": map[string]any{"state": "open", "kind": nil, "reason": nil}},
	}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	signOut := "DELETE /sessions/" + session + "/acp-mcp-servers/docs/sign-in"
	answer := func(prompt string) string {
		t.Helper()
		before := len(e.chunks(session, "agent_message_chunk"))
		if reason := e.stopReason(e.response(e.prompt(session, prompt))); reason != "end_turn" {
			t.Fatalf("%s answered %q", prompt, reason)
		}
		return e.chunks(session, "agent_message_chunk")[before:]
	}

	if text := answer("/mcp-sign-out"); !strings.Contains(text, "/mcp-sign-out <server>") || d.count(signOut) != 0 {
		t.Fatalf("without a name: %q", text)
	}
	if text := answer("/mcp-sign-out\tdocs"); !strings.Contains(text, `Signed out of MCP server "docs"`) || !strings.Contains(text, "for workspace "+workspace) || d.count(signOut) != 1 {
		t.Fatalf("signing out answered %q after %d sign-outs", text, d.count(signOut))
	}
	d.mu.Lock()
	d.signOut = func(w http.ResponseWriter) {
		testwire.WriteProblem(w, http.StatusConflict, "overlay_reattach_required", "nothing holds https://docs.example/mcp?tenant=hidden")
	}
	d.mu.Unlock()
	if text := answer("/mcp-sign-out docs"); !strings.Contains(text, "albedo lost this session's MCP servers in a restart") || strings.Contains(text, "tenant") {
		t.Fatalf("a refused sign-out answered %q", text)
	}
}

func optionByID(options []option, id settingID) option {
	for _, candidate := range options {
		if candidate.ID == id {
			return candidate
		}
	}
	return option{}
}

func values(offered option) []string {
	result := make([]string, 0, len(offered.Choices))
	for _, candidate := range offered.Choices {
		result = append(result, candidate.Value)
	}
	return result
}

func equalValues(left, right []string) bool {
	return slices.Equal(left, right)
}

func TestConfigOptionsReportTheSessionCatalogue(t *testing.T) {
	window := 200000
	options := configOptions(app.ACPSettings{
		Models:     []string{"fixture/model", "other/model"},
		Model:      "fixture/model",
		Efforts:    map[string][]string{"fixture/model": {"low", "high"}},
		Effort:     "high",
		Windows:    map[string][]int{"fixture/model": {100000, window, 980_000}},
		Window:     &window,
		Strategies: []string{"rolling", "snapcompact"},
		Strategy:   "snapcompact",
	})
	if len(options) != 4 {
		t.Fatalf("options: %+v", options)
	}
	model := options[0]
	if model.ID != idModel || model.Category != categoryModel || model.Type != selectType || model.Current != "fixture/model" {
		t.Fatalf("model option: %+v", model)
	}
	if !equalValues(values(model), []string{"fixture/model", "other/model"}) {
		t.Fatalf("model choices: %+v", values(model))
	}
	effort := options[1]
	if effort.ID != idEffort || effort.Category != categoryThinking || effort.Current != "high" {
		t.Fatalf("effort option: %+v", effort)
	}
	if !equalValues(values(effort), []string{"default", "low", "high"}) {
		t.Fatalf("effort choices: %+v", values(effort))
	}
	context := options[2]
	if context.ID != idWindow || context.Category != categoryModifier || context.Current != "200000" {
		t.Fatalf("window option: %+v", context)
	}
	if !equalValues(values(context), []string{"0", "100000", "200000", "980000"}) {
		t.Fatalf("window choices: %+v", values(context))
	}
	if context.Choices[1].Name != "100k" || context.Choices[3].Name != "1M" {
		t.Fatalf("window labels: %+v", context.Choices)
	}
	strategy := options[3]
	if strategy.ID != idStrategy || strategy.Current != "snapcompact" {
		t.Fatalf("strategy option: %+v", strategy)
	}
	if !equalValues(values(strategy), []string{"auto", "rolling", "snapcompact"}) {
		t.Fatalf("strategy choices: %+v", values(strategy))
	}
}

func TestEffortOptionSurvivesAModelWithoutLevels(t *testing.T) {
	options := configOptions(app.ACPSettings{Model: "fixture/model", Effort: app.EffortInherit})
	if len(options) != 2 || options[0].ID != idEffort {
		t.Fatalf("options: %+v", options)
	}
	effort := options[0]
	if effort.Current != "default" || !equalValues(values(effort), []string{"default"}) {
		t.Fatalf("effort option: %+v", effort)
	}
	if _, offered := (windowOption{}).offer(app.ACPSettings{Model: "fixture/model"}); offered {
		t.Fatal("a model without windows offered a context window")
	}
}

type recordingBackend struct {
	*fakeBackend

	settings app.ACPSettings
	set      chan settingID
	written  []string
}

func (b *recordingBackend) Settings(context.Context, string) (app.ACPSettings, error) {
	return b.settings, nil
}

func (b *recordingBackend) SetModel(_ context.Context, _, model string) error {
	b.set <- idModel
	b.written = append(b.written, model)
	b.settings.Model = model
	return nil
}

func (b *recordingBackend) SetEffort(_ context.Context, _, effort string) error {
	b.set <- idEffort
	b.written = append(b.written, effort)
	b.settings.Effort = effort
	return nil
}

func (b *recordingBackend) SetContextWindow(_ context.Context, _ string, tokens *int) error {
	b.set <- idWindow
	if tokens == nil {
		b.written = append(b.written, "automatic")
		b.settings.Window = nil
		return nil
	}
	b.written = append(b.written, strconv.Itoa(*tokens))
	window := *tokens
	b.settings.Window = &window
	return nil
}

func (b *recordingBackend) SetCompactionStrategy(_ context.Context, _ string, strategy *string) error {
	b.set <- idStrategy
	value := ""
	if strategy != nil {
		value = *strategy
	}
	b.written = append(b.written, "strategy:"+value)
	b.settings.Strategy = value
	return nil
}

func configureRequest(id, setting, value string) request {
	params, err := json.Marshal(map[string]string{"sessionId": "session", "configId": setting, "value": value})
	if err != nil {
		panic(err)
	}
	return request{ID: json.RawMessage(id), Params: params}
}

func configuredSession(t *testing.T, settings app.ACPSettings) (*adapter, *session, *recordingBackend) {
	t.Helper()
	a, s, backend := testAdapterSession(t)
	recorder := &recordingBackend{fakeBackend: backend, settings: settings, set: make(chan settingID, 4)}
	s.backend = recorder
	a.sessions = map[string]*session{s.id: s}
	s.settings = settings
	return a, s, recorder
}

func TestAModelChangeKeepsTheSavedWindow(t *testing.T) {
	window := 200000
	a, s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a", "b/b"},
		Model:   "a/a",
		Efforts: map[string][]string{},
		Windows: map[string][]int{},
		Window:  &window,
	})
	a.setConfigOption(configureRequest("1", "model", "b/b"))
	<-backend.set
	<-s.io.writer.flush()
	if s.settings.Window == nil || *s.settings.Window != window {
		t.Fatalf("saved window lost on model switch: %+v", s.settings.Window)
	}
	if s.settings.Model != "b/b" {
		t.Fatalf("model was not adopted: %+v", s.settings)
	}
}

func TestAWindowChangeInvalidatesTheCachedUsageWindow(t *testing.T) {
	a, s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{},
		Windows: map[string][]int{"a/a": {100000, 200000}},
		Effort:  app.EffortInherit,
	})
	s.usage.window.phase = windowKnown
	s.usage.window.tokens = 100000
	a.setConfigOption(configureRequest("2", "contextWindow", "200000"))
	<-backend.set
	<-s.io.writer.flush()
	if s.usage.window.phase != windowUnknown {
		t.Fatalf("cached usage window survived a window change: %+v", s.usage.window)
	}
	if s.settings.Window == nil || *s.settings.Window != 200000 {
		t.Fatalf("window was not adopted: %+v", s.settings.Window)
	}
}

func TestSelectingAutomaticStrategyClearsTheSessionChoice(t *testing.T) {
	a, s, backend := configuredSession(t, app.ACPSettings{
		Models:     []string{"a/a"},
		Model:      "a/a",
		Efforts:    map[string][]string{},
		Windows:    map[string][]int{},
		Strategies: []string{"rolling"},
		Strategy:   "rolling",
	})
	a.setConfigOption(configureRequest("3", "compactionStrategy", "auto"))
	<-backend.set
	<-s.io.writer.flush()
	if len(backend.written) != 1 || backend.written[0] != "strategy:" {
		t.Fatalf("automatic strategy did not clear the choice: %v", backend.written)
	}
	if s.settings.Strategy != "" {
		t.Fatalf("strategy was not adopted: %+v", s.settings.Strategy)
	}
	strategy := optionByID(configOptions(s.settings), idStrategy)
	if strategy.Current != "auto" {
		t.Fatalf("reported strategy: %+v", strategy)
	}
}

func TestSelectingTheCurrentValueWritesNothing(t *testing.T) {
	a, s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": {"low"}},
		Windows: map[string][]int{},
		Effort:  "low",
	})
	a.setConfigOption(configureRequest("4", "effort", "low"))
	<-s.io.writer.flush()
	if len(backend.written) != 0 {
		t.Fatalf("a no-op choice wrote %v", backend.written)
	}
}

func TestRefusedChoices(t *testing.T) {
	a, s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": {"low"}},
		Windows: map[string][]int{"a/a": {100000}},
		Effort:  app.EffortInherit,
	})
	a.setConfigOption(configureRequest("5", "unknownOption", "x"))
	a.setConfigOption(configureRequest("6", "model", "b/b"))
	a.setConfigOption(configureRequest("7", "contextWindow", "300000"))
	<-s.io.writer.flush()
	if len(backend.written) != 0 {
		t.Fatalf("a refused choice wrote %v", backend.written)
	}
	if s.settings.Model != "a/a" {
		t.Fatalf("a refused model change was adopted: %+v", s.settings)
	}
}

type blockingConfigBackend struct {
	*recordingBackend

	entered chan struct{}
	release chan struct{}
}

func (b *blockingConfigBackend) SetModel(context.Context, string, string) error {
	b.entered <- struct{}{}
	<-b.release
	return nil
}

func TestAConfigChangeKeepsUncertainObservation(t *testing.T) {
	a, s, backend := configuredSession(t, app.ACPSettings{Models: []string{"a/a", "b/b"}, Model: "a/a", Efforts: map[string][]string{}, Windows: map[string][]int{}})
	blocking := &blockingConfigBackend{recordingBackend: backend, entered: make(chan struct{}, 1), release: make(chan struct{})}
	s.backend = blocking
	done := make(chan struct{})
	go func() {
		a.setConfigOption(configureRequest("8", "model", "b/b"))
		close(done)
	}()
	<-blocking.entered
	s.mu.Lock()
	s.fail("Session stream ended")
	s.mu.Unlock()
	close(blocking.release)
	<-done
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != lost {
		t.Fatalf("config change erased uncertain observation: %v", s.observation)
	}
	if s.settings.Model == "b/b" {
		t.Fatal("config change applied a model after observation was lost")
	}
}

type uncertainWriteBackend struct {
	*recordingBackend
}

func (b *uncertainWriteBackend) SetModel(context.Context, string, string) error {
	return &daemon.UncertainOutcomeError{}
}

func TestAnUncertainConfigWriteRequiresResume(t *testing.T) {
	a, s, backend := configuredSession(t, app.ACPSettings{Models: []string{"a/a", "b/b"}, Model: "a/a", Efforts: map[string][]string{}, Windows: map[string][]int{}})
	s.backend = &uncertainWriteBackend{recordingBackend: backend}
	a.setConfigOption(configureRequest("9", "model", "b/b"))
	<-s.io.writer.flush()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != lost {
		t.Fatalf("an uncertain write kept observing: %v", s.observation)
	}
	if s.settings.Model != "a/a" {
		t.Fatalf("an uncertain write was adopted: %+v", s.settings)
	}
}

func TestSelectingAutomaticClearsTheSavedWindow(t *testing.T) {
	window := 120000
	a, s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{},
		Windows: map[string][]int{"a/a": {100000, 200000}},
		Window:  &window,
	})
	before := optionByID(configOptions(s.settings), idWindow)
	if before.Current != "120000" || !equalValues(values(before), []string{"0", "100000", "200000", "120000"}) {
		t.Fatalf("a saved window cannot be cleared: %+v", before)
	}
	a.setConfigOption(configureRequest("12", "contextWindow", "0"))
	<-backend.set
	<-s.io.writer.flush()
	if len(backend.written) != 1 || backend.written[0] != "automatic" {
		t.Fatalf("automatic did not clear the window: %v", backend.written)
	}
	if s.settings.Window != nil {
		t.Fatalf("cleared window still saved: %+v", s.settings.Window)
	}
	after := optionByID(configOptions(s.settings), idWindow)
	if after.Current != "0" || !equalValues(values(after), []string{"0", "100000", "200000"}) {
		t.Fatalf("window after clearing: %+v", after)
	}
}

func TestNoSavedEffortReadsAsTheModelDefault(t *testing.T) {
	a, s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": {"low", "high"}},
		Windows: map[string][]int{},
	})
	offered := optionByID(configOptions(s.settings), idEffort)
	if offered.Current != "default" || !equalValues(values(offered), []string{"default", "low", "high"}) {
		t.Fatalf("effort without a saved level: %+v", offered)
	}
	if offered.offered(app.EffortInherit) {
		t.Fatalf("a session scoped selector still offers inherit: %+v", offered)
	}
	a.setConfigOption(configureRequest("13", "effort", "default"))
	<-s.io.writer.flush()
	if len(backend.written) != 0 {
		t.Fatalf("choosing the shown default wrote %v", backend.written)
	}
}

func TestAStoredInheritReadsAsTheModelDefault(t *testing.T) {
	_, s, _ := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": {"low"}},
		Windows: map[string][]int{},
		Effort:  app.EffortInherit,
	})
	offered := optionByID(configOptions(s.settings), idEffort)
	if offered.Current != "default" || offered.offered(app.EffortInherit) {
		t.Fatalf("a stored inherit: %+v", offered)
	}
	if !offered.offered("default") || !offered.offered("low") {
		t.Fatalf("levels lost: %+v", offered)
	}
}

func TestACatalogueWithoutTheSessionModelKeepsTheModelSelected(t *testing.T) {
	_, s, _ := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "gone/model",
		Efforts: map[string][]string{},
		Windows: map[string][]int{},
	})
	model := optionByID(configOptions(s.settings), idModel)
	if model.Current != "gone/model" || !model.offered("gone/model") {
		t.Fatalf("a model no catalogue lists is not selectable: %+v", model)
	}
}
