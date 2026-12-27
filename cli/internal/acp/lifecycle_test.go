package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/testwire"
)

const lifecycleSession = "01a0fcea-2b00-7000-8000-000000000001"

// lifecycleBackend answers the requests that attach, release and delete a
// session, and records what each one did.
type lifecycleBackend struct {
	*fakeBackend

	onResume   func(context.Context) error
	releases   chan string
	warnings   []string
	deletes    chan string
	releaseErr error
	deleteErr  error
}

func (b *lifecycleBackend) Catalog(context.Context) (app.ACPSettings, error) {
	return app.ACPSettings{Efforts: map[string][]string{}, Windows: map[string][]int{}}, nil
}

func (b *lifecycleBackend) Refresh(_ context.Context, _ string, settings app.ACPSettings) (app.ACPSettings, error) {
	return settings, nil
}

func (b *lifecycleBackend) Resume(ctx context.Context, id, _ string, _ []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	if b.onResume != nil {
		if err := b.onResume(ctx); err != nil {
			return protocol.ACPAttachment{}, err
		}
	}
	return protocol.ACPAttachment{SessionID: id, Lease: protocol.ACPLease{HeartbeatMs: 60_000, LeaseMs: 120_000}, Warnings: b.warnings}, nil
}

func (b *lifecycleBackend) Release(_ context.Context, id string) error {
	b.releases <- id
	return b.releaseErr
}

func (b *lifecycleBackend) Delete(_ context.Context, id string) error {
	b.deletes <- id
	return b.deleteErr
}

// Observer is never streamed here: the adapter's watch seam replaces the stream.
func (b *lifecycleBackend) Observer(string, protocol.Cursor) *daemon.ChatClient {
	return &daemon.ChatClient{}
}

func testAdapter(t *testing.T) (*adapter, *lifecycleBackend) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	backend := &lifecycleBackend{
		fakeBackend: &fakeBackend{written: make(chan []byte, 64)},
		releases:    make(chan string, 8),
		deletes:     make(chan string, 8),
	}
	a := &adapter{initialized: true, ctx: ctx, sessions: map[string]*session{}, cancel: cancel, backend: backend, diagnostics: io.Discard, writer: newWriter(capturedWriter{backend.written})}
	a.watch = func(ctx context.Context, _ func(daemon.StreamEvent) error, _ func()) error {
		<-ctx.Done()
		return ctx.Err()
	}
	go a.writer.run(ctx)
	return a, backend
}

func lifecycleParams() json.RawMessage {
	params, err := json.Marshal(map[string]any{"sessionId": lifecycleSession, "cwd": "/workspace", "mcpServers": []any{}})
	if err != nil {
		panic(err)
	}
	return params
}

func readResponse(t *testing.T, written <-chan []byte, id float64) map[string]any {
	t.Helper()
	deadline := time.After(30 * time.Second)
	for {
		select {
		case data := <-written:
			var message map[string]any
			if json.Unmarshal(bytes.TrimSpace(data), &message) != nil {
				t.Fatalf("unreadable message: %s", data)
			}
			if message["id"] == id {
				return message
			}
		case <-deadline:
			t.Fatalf("no response for %v", id)
		}
	}
}

func attachSession(t *testing.T, a *adapter, backend *lifecycleBackend) {
	t.Helper()
	a.handle(request{ID: json.RawMessage(`1`), Method: methodResume, Params: lifecycleParams()}, "test")
	if response := readResponse(t, backend.written, 1); response["error"] != nil {
		t.Fatalf("resume failed: %v", response["error"])
	}
	if a.attached(lifecycleSession) == nil {
		t.Fatal("resume did not attach the session")
	}
}

func TestAFailedDeleteKeepsTheSessionAttached(t *testing.T) {
	a, backend := testAdapter(t)
	attachSession(t, a, backend)
	backend.deleteErr = errors.New("deletion is incomplete")
	a.handle(request{ID: json.RawMessage(`2`), Method: methodDelete, Params: lifecycleParams()}, "test")
	if response := readResponse(t, backend.written, 2); response["error"] == nil {
		t.Fatalf("a refused delete answered success: %v", response)
	}
	if id := receive(t, backend.deletes); id != lifecycleSession {
		t.Fatalf("deleted %q", id)
	}
	if a.attached(lifecycleSession) == nil {
		t.Fatal("a refused delete detached the session anyway")
	}
}

func TestASuccessfulDeleteDetachesTheSession(t *testing.T) {
	a, backend := testAdapter(t)
	attachSession(t, a, backend)
	a.handle(request{ID: json.RawMessage(`2`), Method: methodDelete, Params: lifecycleParams()}, "test")
	if response := readResponse(t, backend.written, 2); response["error"] != nil {
		t.Fatalf("delete failed: %v", response["error"])
	}
	if id := receive(t, backend.deletes); id != lifecycleSession {
		t.Fatalf("deleted %q", id)
	}
	if a.attached(lifecycleSession) != nil {
		t.Fatal("a deleted session stayed attached")
	}
}

func TestCloseWaitsForAnInFlightResume(t *testing.T) {
	a, backend := testAdapter(t)
	entered, release := make(chan struct{}), make(chan struct{})
	backend.onResume = func(context.Context) error {
		close(entered)
		<-release
		return nil
	}
	a.handle(request{ID: json.RawMessage(`1`), Method: methodResume, Params: lifecycleParams()}, "test")
	<-entered
	a.handle(request{ID: json.RawMessage(`2`), Method: methodClose, Params: lifecycleParams()}, "test")
	select {
	case id := <-backend.releases:
		t.Fatalf("close released %q while its resume was still running", id)
	case <-time.After(150 * time.Millisecond):
	}
	close(release)
	readResponse(t, backend.written, 1)
	readResponse(t, backend.written, 2)
	if id := receive(t, backend.releases); id != lifecycleSession {
		t.Fatalf("released %q", id)
	}
	if a.attached(lifecycleSession) != nil {
		t.Fatal("a closed session stayed attached")
	}
}

func TestLoadFailsWhenTheStreamNeverSubscribes(t *testing.T) {
	a, _ := testAdapter(t)
	a.watch = func(context.Context, func(daemon.StreamEvent) error, func()) error {
		return errors.New("connection refused")
	}
	current := &session{io: &a.sessionIO, backend: a.backend, ctx: a.ctx, cancelSession: func() {}, id: lifecycleSession, watch: a.watch, reconciler: newReconciler()}
	current.observation = buffering
	current.start()
	err := current.load(request{ID: json.RawMessage(`1`)})
	failure, ok := errors.AsType[*rpcError](err)
	if !ok || failure.Data["reason"] != "observation_uncertain" {
		t.Fatalf("load without a stream: %v", err)
	}
}

func TestCancelDuringReconnectAndRetryAfterStreamFailure(t *testing.T) {
	a, backend := testAdapter(t)
	ctx, cancel := context.WithCancel(a.ctx)
	cancel()
	a.sessions[lifecycleSession] = &session{
		observation: disconnected,
		io:          &a.sessionIO, id: lifecycleSession, cwd: "/workspace", ctx: ctx, cancelSession: cancel,
	}
	entered := make(chan struct{}, 1)
	fail := make(chan struct{})
	a.watch = func(ctx context.Context, _ func(daemon.StreamEvent) error, _ func()) error {
		entered <- struct{}{}
		select {
		case <-fail:
			return errors.New("stream rejected")
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	params, err := json.Marshal(map[string]any{"sessionId": lifecycleSession, "prompt": []map[string]string{{"type": "text", "text": "hello"}}})
	if err != nil {
		t.Fatal(err)
	}
	prompt := request{ID: json.RawMessage("1"), Method: methodPrompt, Params: params}
	a.handle(prompt, "")
	select {
	case <-entered:
	case <-time.After(30 * time.Second):
		t.Fatal("reconnect did not start")
	}
	a.handle(request{Method: methodCancel, Params: lifecycleParams()}, "")
	result := readResponse(t, backend.written, 1)["result"]
	if result == nil || result.(map[string]any)["stopReason"] != "cancelled" {
		t.Fatalf("cancelled prompt returned %v", result)
	}
	close(fail)
	a.workers.Wait()
	receive(t, backend.releases)
	prompt.ID = json.RawMessage("2")
	a.handle(prompt, "")
	a.workers.Wait()
	receive(t, backend.releases)
	if failure := readResponse(t, backend.written, 2)["error"]; failure == nil {
		t.Fatal("admitted prompt without a working stream")
	}
}

// renewBackend attaches with a short advertised lease and records renewals.
type renewBackend struct {
	*lifecycleBackend

	renewed chan struct{}
	lease   protocol.ACPLease
}

func (b *renewBackend) Resume(context.Context, string, string, []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	return protocol.ACPAttachment{SessionID: lifecycleSession, Lease: b.lease}, nil
}

func (b *renewBackend) Renew(ctx context.Context, _ string) error {
	select {
	case b.renewed <- struct{}{}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// The daemon's lease lives only as long as the adapter renews it, and the
// daemon tells the adapter how often to renew in the attach response. The
// lease itself is checked against an injected clock in
// apps/albedo/test/albedo/assembly/acp/acp_attachments_test.gleam; this checks the
// other half: the adapter renews at the advertised heartbeat, not at a
// constant of its own. With a 40 ms heartbeat and a lease far longer than the
// test, an adapter that ignored the advertisement (its fallback is 5 s) would
// not renew at all here, and one that renewed in a busy loop would renew far
// faster than the heartbeat.
func TestTheAdapterRenewsAtTheAdvertisedHeartbeat(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const heartbeat = 40 * time.Millisecond
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		lifecycle := &lifecycleBackend{
			fakeBackend: &fakeBackend{written: make(chan []byte, 64)},
			releases:    make(chan string, 8),
			deletes:     make(chan string, 8),
		}
		backend := &renewBackend{
			lifecycleBackend: lifecycle,
			lease:            protocol.ACPLease{HeartbeatMs: heartbeat.Milliseconds(), LeaseMs: 600_000},
			renewed:          make(chan struct{}, 64),
		}
		a := &adapter{initialized: true, ctx: ctx, sessions: map[string]*session{}, cancel: cancel, backend: backend, diagnostics: io.Discard, writer: newWriter(capturedWriter{lifecycle.written})}
		a.watch = func(ctx context.Context, _ func(daemon.StreamEvent) error, _ func()) error {
			<-ctx.Done()
			return ctx.Err()
		}
		go a.writer.run(ctx)
		a.handle(request{ID: json.RawMessage(`1`), Method: methodResume, Params: lifecycleParams()}, "test")
		if response := readResponse(t, lifecycle.written, 1); response["error"] != nil {
			t.Fatalf("resume failed: %v", response["error"])
		}
		for renewal := range 3 {
			time.Sleep(heartbeat - time.Millisecond)
			synctest.Wait()
			if got := len(backend.renewed); got != 0 {
				t.Fatalf("heartbeat %d: got %d early renewals", renewal+1, got)
			}
			time.Sleep(time.Millisecond)
			synctest.Wait()
			if got := len(backend.renewed); got != 1 {
				t.Fatalf("heartbeat %d: got %d renewals, want one", renewal+1, got)
			}
			<-backend.renewed
		}
	})
}

type setupBackend struct {
	Backend

	conn    *daemon.Connection
	entered chan struct{}
	unblock chan struct{}
	calls   chan string
}

func (b *setupBackend) Catalog(context.Context) (app.ACPSettings, error) {
	return app.ACPSettings{Models: []string{"fixture/model"}, Efforts: map[string][]string{}, Windows: map[string][]int{}}, nil
}

func (b *setupBackend) Refresh(_ context.Context, _ string, settings app.ACPSettings) (app.ACPSettings, error) {
	settings.Model = "fixture/model"
	settings.Effort = app.EffortInherit
	return settings, nil
}

func (b *setupBackend) Observer(id string, cursor protocol.Cursor) *daemon.ChatClient {
	client := daemon.NewChatClient(b.conn, id)
	client.SeedCursor(cursor)
	return client
}

func (b *setupBackend) Resume(_ context.Context, id, cwd string, _ []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	b.calls <- cwd
	cutoff := int64(0)
	if cwd == "/blocked" {
		cutoff = 1
	}
	return protocol.ACPAttachment{SessionID: id, Cursor: protocol.Cursor{Generation: testwire.GenerationA}, HistoryCutoff: cutoff}, nil
}

func (b *setupBackend) New(ctx context.Context, cwd string, servers []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	return b.Resume(ctx, "00000000-0000-0000-0000-000000000002", cwd, servers)
}

func (b *setupBackend) Release(context.Context, string) error {
	panic("replacement released the daemon lease")
}

func (b *setupBackend) List(context.Context, *string, *string) (protocol.SessionPage, error) {
	return protocol.SessionPage{}, nil
}

func (b *setupBackend) History(ctx context.Context, _ string, _ daemon.ACPHistoryCursor, _ int64) ([]daemon.StreamEvent, daemon.ACPHistoryCursor, error) {
	close(b.entered)
	select {
	case <-b.unblock:
		return nil, daemon.ACPHistoryCursor{Position: 1, Done: true}, nil
	case <-ctx.Done():
		return nil, daemon.ACPHistoryCursor{}, ctx.Err()
	}
}

func TestBlockedLoadAllowsOtherSessionsAndOrdersReplacement(t *testing.T) {
	a, _, wire := testAdapterSession(t)
	server := testwire.NewDaemonWithEvents(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/acp-plan") {
			// What the daemon answers for a session it holds no ACP marker for.
			testwire.WriteProblem(w, http.StatusConflict, "not_acp_session", "this session was not created over ACP")
			return
		}
		testwire.WriteProblem(w, http.StatusNotFound, "session_not_found", "no such session")
	}), func(ctx context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		// The daemon accepts a follow from the attachment's cursor with an
		// empty catch-up batch; the attachment stands in for the reset.
		stream.Batch(map[string]any{"generation": testwire.GenerationA, "cursor": 0, "events": []any{}})
		<-ctx.Done()
	})
	t.Cleanup(server.Close)
	b := &setupBackend{conn: daemon.NewConnection(daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port}, nil), entered: make(chan struct{}), unblock: make(chan struct{}), calls: make(chan string, 8)}
	a.backend = b
	a.sessions = map[string]*session{}
	t.Cleanup(func() {
		a.cancel()
		a.mu.Lock()
		for _, current := range a.sessions {
			current.stop()
		}
		a.mu.Unlock()
	})
	t.Cleanup(a.cancel)
	requestFor := func(name method, id, cwd string) request {
		params, err := json.Marshal(map[string]any{"sessionId": id, "cwd": cwd, "mcpServers": []any{}})
		if err != nil {
			t.Fatal(err)
		}
		return request{Method: name, ID: json.RawMessage("1"), Params: params}
	}
	id := "00000000-0000-0000-0000-000000000001"
	loadDone := make(chan struct{})
	go func() { a.reserve(requestFor(methodLoad, id, "/blocked"), a.setup)(); close(loadDone) }()
	select {
	case <-b.entered:
	case <-time.After(30 * time.Second):
		t.Fatal("history not reached")
	}
	first := a.reserve(requestFor(methodResume, id, "/first"), a.setup)
	second := a.reserve(requestFor(methodResume, id, "/second"), a.setup)
	done := make(chan struct{})
	go func() { second(); close(done) }()
	go first()
	otherDone := make(chan struct{})
	go func() {
		a.list(request{ID: json.RawMessage("2"), Params: json.RawMessage("{}")})
		a.reserve(requestFor(methodNew, "", "/new"), a.setup)()
		a.reserve(requestFor(methodResume, "00000000-0000-0000-0000-000000000003", "/other"), a.setup)()
		close(otherDone)
	}()
	select {
	case <-otherDone:
	case <-time.After(30 * time.Second):
		t.Fatal("blocked load stalled another session")
	}
	close(b.unblock)
	select {
	case <-loadDone:
	case <-time.After(30 * time.Second):
		t.Fatal("load did not finish")
	}
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("replacement did not finish")
	}
	var calls []string
	for len(b.calls) > 0 {
		calls = append(calls, <-b.calls)
	}
	if len(calls) != 5 || calls[0] != "/blocked" || calls[3] != "/first" || calls[4] != "/second" {
		t.Fatalf("attachment order %v", calls)
	}
	a.mu.Lock()
	current := a.sessions[id]
	a.mu.Unlock()
	if current == nil || current.ctx.Err() != nil {
		t.Fatal("stale replacement installed")
	}
	<-a.writer.flush()
	responses := 0
	for len(wire.written) > 0 {
		var message map[string]any
		if err := json.Unmarshal(<-wire.written, &message); err != nil {
			t.Fatal(err)
		}
		if _, ok := message["id"]; ok {
			responses++
		}
	}
	if responses != 6 {
		t.Fatalf("responses: %d", responses)
	}
}

type refusedResumeBackend struct {
	Backend

	prior *session
}

func (b refusedResumeBackend) Catalog(context.Context) (app.ACPSettings, error) {
	return app.ACPSettings{}, nil
}

func (b refusedResumeBackend) Resume(context.Context, string, string, []protocol.ACPMCPServer) (protocol.ACPAttachment, error) {
	b.prior.mu.Lock()
	defer b.prior.mu.Unlock()
	//nolint:contextcheck // simulates a live stream event on the prior session's own context, independent of the resume RPC ctx
	if err := b.prior.consumeLocked(daemon.StreamEvent{Type: daemon.EventText, TurnID: "turn", MessageID: "live", Text: "during validation"}); err != nil {
		return protocol.ACPAttachment{}, err
	}
	return protocol.ACPAttachment{}, &daemon.APIError{StatusCode: 409, Code: "workspace_mismatch"}
}

func (b refusedResumeBackend) Release(context.Context, string) error {
	panic("a rejected replacement released its lease")
}

func TestPauseAndResumeKeepUncertainObservation(t *testing.T) {
	s, _ := testSession(t)
	s.mu.Lock()
	s.observation = lost
	s.buffered = []daemon.StreamEvent{{Type: daemon.EventText, Text: "old"}}
	s.mu.Unlock()
	s.pauseObservation()
	s.mu.Lock()
	paused := s.observation
	s.mu.Unlock()
	if paused != lost {
		t.Fatalf("pause erased uncertain observation: %v", paused)
	}
	s.resumeObservation()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != lost || len(s.buffered) != 1 {
		t.Fatalf("resume drained an uncertain observer: %+v", s)
	}
}

func TestParseSetupAcceptsNullMCPServers(t *testing.T) {
	for _, name := range []method{methodNew, methodLoad, methodResume} {
		params := json.RawMessage(`{"cwd":"/tmp","sessionId":"00000000-0000-0000-0000-000000000001","mcpServers":null}`)
		if _, refusal := parseSetup(request{Method: name, Params: params}); refusal != nil {
			t.Fatalf("%s rejected null mcpServers: %v", name, refusal)
		}
		// A relative cwd is refused before any session exists.
		for _, cwd := range []string{"relative/project", "", "./x", "~/x"} {
			params := json.RawMessage(`{"cwd":"` + cwd + `","mcpServers":[]}`)
			if _, refusal := parseSetup(request{Method: name, Params: params}); refusal == nil || refusal.Code != -32602 {
				t.Fatalf("%s accepted cwd %q: %v", name, cwd, refusal)
			}
		}
	}
}

func TestRejectedReplacementKeepsObserverAndBufferedOutput(t *testing.T) {
	a, s, wire := testAdapterSession(t)
	s.id = "00000000-0000-0000-0000-000000000001"
	s.turn = "turn"
	a.sessions = map[string]*session{s.id: s}
	a.backend = refusedResumeBackend{prior: s}
	s.backend = a.backend
	a.setup(request{Method: methodResume, ID: json.RawMessage("1"), Params: json.RawMessage(`{"sessionId":"00000000-0000-0000-0000-000000000001","cwd":"/wrong","mcpServers":[]}`)})
	<-s.io.writer.flush()
	if a.sessions[s.id] != s || s.ctx.Err() != nil || s.observation == lost || s.observation == buffering || s.live["live"] == nil || s.live["live"].bytes != len("during validation") {
		t.Fatal("rejected replacement changed the existing observer")
	}
	if len(wire.written) != 2 {
		t.Fatalf("expected buffered update and refusal, got %d messages", len(wire.written))
	}
}

type replayBackend struct {
	Backend

	history        func(int64) ([]daemon.StreamEvent, int64, error)
	historyContext func(context.Context, int64) ([]daemon.StreamEvent, int64, error)
}

func (b replayBackend) History(ctx context.Context, _ string, cursor daemon.ACPHistoryCursor, cutoff int64) ([]daemon.StreamEvent, daemon.ACPHistoryCursor, error) {
	var events []daemon.StreamEvent
	var position int64
	var err error
	if b.historyContext != nil {
		events, position, err = b.historyContext(ctx, cursor.Position)
	} else {
		events, position, err = b.history(cursor.Position)
	}
	return events, daemon.ACPHistoryCursor{Position: position, Token: strconv.FormatInt(position, 10), Done: position >= cutoff}, err
}

func TestLoadOrdersReplayResponseAndLive(t *testing.T) {
	s, backend := testSession(t)
	s.turn = "turn"
	s.observation = buffering
	s.historyCutoff = 2
	s.backend = replayBackend{history: func(after int64) ([]daemon.StreamEvent, int64, error) {
		if after == 0 {
			s.mu.Lock()
			err := s.consumeLocked(daemon.StreamEvent{Type: daemon.EventText, TurnID: "turn", MessageID: "later", Text: "live"})
			s.mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
		}
		return []daemon.StreamEvent{{Type: daemon.EventMessage, EntryID: []string{"a", "b"}[after], Text: "same"}}, after + 1, nil
	}}
	if err := s.load(request{ID: json.RawMessage(`1`)}); err != nil {
		t.Fatal(err)
	}
	var messages []map[string]any
	for range 4 {
		var message map[string]any
		if err := json.Unmarshal(<-backend.written, &message); err != nil {
			t.Fatal(err)
		}
		messages = append(messages, message)
	}
	if messages[2]["id"] != float64(1) {
		t.Fatalf("response interleaved: %#v", messages)
	}
	for _, index := range []int{0, 1, 3} {
		if messages[index]["method"] != "session/update" {
			t.Fatal(messages)
		}
	}
	if s.observation != observing || len(s.buffered) > 0 {
		t.Fatal("buffer retained")
	}
}

func TestLoadRejectsOverflowAndCursorReset(t *testing.T) {
	for _, event := range []daemon.StreamEvent{{Type: daemon.EventText, Text: strings.Repeat("x", maxUnsent)}, {Type: daemon.EventReset}} {
		s, _ := testSession(t)
		s.observation = buffering
		s.ready = make(chan struct{})
		if err := s.consumeLocked(event); err == nil {
			t.Fatal("unsafe load accepted")
		}
		if err := s.load(request{ID: json.RawMessage(`1`)}); err == nil {
			t.Fatal("load succeeded after failure")
		}
	}
}

func TestLoadLargeDurableMessageDoesNotOverflowWriter(t *testing.T) {
	s, _ := testSession(t)
	var output bytes.Buffer
	s.io.writer = newWriter(&output)
	go s.io.writer.run(s.ctx)
	s.observation = buffering
	s.historyCutoff = 1
	text := strings.Repeat("\"", maxUnsent+1)
	s.backend = replayBackend{history: func(int64) ([]daemon.StreamEvent, int64, error) {
		return []daemon.StreamEvent{{Type: daemon.EventMessage, EntryID: "durable", Text: text}}, 1, nil
	}}
	if err := s.load(request{ID: json.RawMessage(`1`)}); err != nil {
		t.Fatal(err)
	}
	<-s.io.writer.flush()
	if s.io.writer.failure() != nil || !strings.Contains(output.String(), `"id":1`) {
		t.Fatal("large replay failed")
	}
}

func TestLoadOverflowCancelsOutstandingHistoryRead(t *testing.T) {
	s, _ := testSession(t)
	s.observation = buffering
	s.historyCutoff = 1
	s.backend = replayBackend{historyContext: func(ctx context.Context, _ int64) ([]daemon.StreamEvent, int64, error) {
		s.mu.Lock()
		//nolint:contextcheck // simulates a live stream event on the session's own context, independent of the history RPC ctx
		err := s.consumeLocked(daemon.StreamEvent{Type: daemon.EventText, Text: strings.Repeat("x", maxUnsent)})
		s.mu.Unlock()
		if err == nil {
			t.Error("overflow accepted")
		}
		select {
		case <-ctx.Done():
			return nil, 0, ctx.Err()
		case <-time.After(30 * time.Second):
			t.Error("history read not canceled")
			return nil, 0, errors.New("read timeout")
		}
	}}
	var failure *rpcError
	if err := s.load(request{ID: json.RawMessage(`1`)}); !errors.As(err, &failure) || failure.Data["reason"] != "load_buffer_overflow" {
		t.Fatal(err)
	}
}

// A live daemon note, such as the warning that an editor's MCP server did
// not start, reaches the editor: as a notice when the editor presents them,
// else as agent text, which ACP's Notice allows ("Otherwise, Agents may use
// an agent message when the information should still be surfaced to the
// user"). A note the session replays, or one from another origin, does not.
func TestADaemonNoteReachesTheEditor(t *testing.T) {
	warning := "Warning: MCP server 'gone' is unavailable (it exited); its tools join the session once it connects"
	live := daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: warning, Sequence: 4}

	s, backend := testSession(t)
	s.notices = true
	s.observe(live)
	update := updateOf(t, writtenUpdates(t, s, backend)[0])
	if update["sessionUpdate"] != "notice" || update["severity"] != "info" || update["title"] != warning {
		t.Fatalf("notice: %v", update)
	}

	s, backend = testSession(t)
	s.observe(live)
	update = updateOf(t, writtenUpdates(t, s, backend)[0])
	content, _ := update["content"].(map[string]any)
	if update["sessionUpdate"] != "agent_message_chunk" || update["messageId"] != "acp-notice-4" || content["text"] != warning {
		t.Fatalf("agent text: %v", update)
	}

	s, backend = testSession(t)
	s.notices = true
	s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: warning, Sequence: 5, Replayed: true})
	s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "agent", Text: "progress", Sequence: 6})
	<-s.io.writer.flush()
	if len(backend.written) != 0 {
		t.Fatalf("forwarded %d notes that are not live daemon notes", len(backend.written))
	}
}

// An attach that replaced the editor's MCP servers answers what preparing the
// session warned about, which comes before the stream it starts; the editor
// hears each warning once it has the session.
func TestAnAttachsWarningsReachTheEditor(t *testing.T) {
	d := newFakeDaemon(t)
	warning := "MCP server 'broken' is unavailable (it exited); its tools join the session once it connects"
	d.warnings = []any{warning}
	e := startEditor(t, d.start())
	e.initialize()
	session := e.newSession()
	e.waitUntil("the warning", func() bool {
		return e.chunks(session, "agent_message_chunk") == "Warning: "+warning
	})
}

// An editor that presents notices hears an attach's warnings as notices on
// every attach the adapter makes: session/new, session/load, and the
// reattach after an idle session lost its stream, which keeps presenting
// later daemon notes as notices.
func TestANoticeEditorHearsWarningsOnEveryAttach(t *testing.T) {
	d := newFakeDaemon(t)
	warning := "MCP server 'broken' is unavailable (it exited); its tools join the session once it connects"
	d.warnings = []any{warning}
	e := startEditor(t, d.start())
	e.result(e.request("initialize", map[string]any{"protocolVersion": 1, "clientCapabilities": map[string]any{"session": map[string]any{"notices": map[string]any{}}}}))
	session := e.newSession()
	e.waitUntil("the session/new warning", func() bool { return e.noticeCount(session, "Warning: "+warning) == 1 })
	e.result(e.request("session/load", attachParams(session)))
	e.waitUntil("the session/load warning", func() bool { return e.noticeCount(session, "Warning: "+warning) == 2 })

	e.waitUntil("the session stream", func() bool { return d.subscribed(session) })
	d.crash()
	e.noted("while idle; the next prompt reattaches")
	if reason := e.stopReason(e.response(e.prompt(session, "after the restart"))); reason != "end_turn" {
		t.Fatalf("prompt after the restart answered %q", reason)
	}
	e.waitUntil("the reattach's warning", func() bool { return e.noticeCount(session, "Warning: "+warning) == 3 })
	note := "MCP server 'broken' connected"
	d.publish(d.session(session), map[string]any{"type": "note", "data": map[string]any{"origin": "daemon", "text": note}})
	e.waitUntil("the later note as a notice", func() bool { return e.noticeCount(session, note) == 1 })
	if text := e.chunks(session, "agent_message_chunk"); strings.Contains(text, "Warning") || strings.Contains(text, note) {
		t.Fatalf("a notice went out as agent text: %q", text)
	}
}

// noticeCount counts the notice updates for session titled title.
func (e *fakeEditor) noticeCount(session, title string) int {
	count := 0
	for _, update := range e.updates(session) {
		if update["sessionUpdate"] == "notice" && update["title"] == title {
			count++
		}
	}
	return count
}

// An attach's warnings reach the editor before any live update, here a note
// the stream carried while session/load replayed history.
func TestAttachWarningsComeBeforeLiveUpdates(t *testing.T) {
	a, backend := testAdapter(t)
	a.capabilities.notices = true
	backend.warnings = []string{"broken"}
	a.watch = func(ctx context.Context, consume func(daemon.StreamEvent) error, subscribed func()) error {
		if err := consume(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: "live", Sequence: 1}); err != nil {
			return err
		}
		subscribed()
		<-ctx.Done()
		return ctx.Err()
	}
	a.handle(request{ID: json.RawMessage(`1`), Method: methodLoad, Params: lifecycleParams()}, "test")
	var titles []string
	deadline := time.After(30 * time.Second)
	for len(titles) < 2 {
		select {
		case data := <-backend.written:
			var message struct {
				Params struct {
					Update map[string]any `json:"update"`
				} `json:"params"`
			}
			if err := json.Unmarshal(data, &message); err != nil {
				t.Fatal(err)
			}
			if message.Params.Update["sessionUpdate"] == "notice" {
				titles = append(titles, message.Params.Update["title"].(string))
			}
		case <-deadline:
			t.Fatalf("notices %q", titles)
		}
	}
	if titles[0] != "Warning: broken" || titles[1] != "live" {
		t.Fatalf("notices in order %q", titles)
	}
}

// A warning or daemon note that is empty or only whitespace tells the editor
// nothing, as a notice or as agent text.
func TestABlankWarningSendsNothing(t *testing.T) {
	for _, notices := range []bool{true, false} {
		s, backend := testSession(t)
		s.notices = notices
		s.warnings = []string{"", " \n\t"}
		s.announceWarnings()
		s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: "\n ", Sequence: 2})
		<-s.io.writer.flush()
		if len(backend.written) != 0 {
			t.Fatalf("notices=%v: sent %s for blank text", notices, <-backend.written)
		}
	}
}

// For a v2 editor without notices, each daemon note is agent text under its
// own message id; idle notes, however many, never fill the identities a turn
// reconciles and so never lose the session.
func TestIdleNotesNeverFillReconciliation(t *testing.T) {
	s, backend := testSession(t)
	s.v2 = true
	go func() {
		for {
			select {
			case <-backend.written:
			case <-t.Context().Done():
				return
			}
		}
	}()
	s.mu.Lock()
	defer s.mu.Unlock()
	for sequence := range int64(maxReconciliationEntries + 1) {
		s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: "probe failed", Sequence: sequence + 1})
	}
	if s.observation != observing {
		t.Fatalf("idle notes lost the session: %v", s.failure)
	}
}

// For an editor without notices, a daemon note that arrives while a prompt
// runs waits until that prompt is answered, so it never joins the streamed
// reply.
func TestANoteDuringATurnWaitsForItsAnswer(t *testing.T) {
	s, backend := testSession(t)
	s.prompt(request{ID: json.RawMessage("1")}, []json.RawMessage{})
	receive(t, backend.submitted)
	close(backend.ack)
	s.mu.Lock()
	id := s.active.handle.ID()
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnMembership, TurnID: "turn", SubmissionIDs: []string{id}})
	s.observe(daemon.StreamEvent{Type: daemon.EventText, TurnID: "turn", MessageID: "reply", Text: "Hel"})
	s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: "server came back", Sequence: 5})
	s.observe(daemon.StreamEvent{Type: daemon.EventText, TurnID: "turn", MessageID: "reply", Text: "lo"})
	s.observe(daemon.StreamEvent{Type: daemon.EventTurnCompleted, TurnID: "turn", Outcome: daemon.OutcomeCompleted, SubmissionIDs: []string{id}})
	s.mu.Unlock()
	var order []string
	deadline := time.After(30 * time.Second)
	for !slices.Contains(order, "server came back") {
		select {
		case data := <-backend.written:
			var message struct {
				Params struct {
					Update struct {
						Content struct {
							Text string `json:"text"`
						} `json:"content"`
					} `json:"update"`
				} `json:"params"`
				ID json.RawMessage `json:"id"`
			}
			if err := json.Unmarshal(data, &message); err != nil {
				t.Fatal(err)
			}
			if message.ID != nil {
				order = append(order, "answer")
			} else {
				order = append(order, message.Params.Update.Content.Text)
			}
		case <-deadline:
			t.Fatalf("written %q", order)
		}
	}
	if answer := slices.Index(order, "answer"); answer < 0 || answer > slices.Index(order, "server came back") {
		t.Fatalf("the note joined the turn: %q", order)
	}
}

// Notes held during a turn keep one copy of each text and at most
// maxHeldNotes, the newest, and say how many older ones were dropped.
func TestHeldNotesAreBounded(t *testing.T) {
	s, backend := testSession(t)
	s.mu.Lock()
	s.turn = "turn"
	for i := range maxHeldNotes + 3 {
		s.notice(fmt.Sprintf("note %d", i), fmt.Sprintf("acp-notice-%d", i))
		s.notice(fmt.Sprintf("note %d", i), fmt.Sprintf("acp-notice-again-%d", i))
	}
	s.turn = ""
	s.runEffects(nil)
	s.mu.Unlock()
	var texts []string
	for _, message := range writtenUpdates(t, s, backend) {
		content, _ := updateOf(t, message)["content"].(map[string]any)
		texts = append(texts, content["text"].(string))
	}
	want := []string{"albedo dropped 3 earlier notes it held during the turn."}
	for i := 3; i < maxHeldNotes+3; i++ {
		want = append(want, fmt.Sprintf("note %d", i))
	}
	if !slices.Equal(texts, want) {
		t.Fatalf("released %q", texts)
	}
}

// An editor that stops reading loses the oldest notices, not its adapter:
// notes alone never fill the stdout queue, and once the editor reads again
// it hears the newest and how many were dropped.
func TestAStalledEditorDropsNoticesNotTheAdapter(t *testing.T) {
	a, s, backend := testAdapterSession(t)
	s.notices = true
	padding := strings.Repeat("n", 1024)
	count := int64(2 * maxUnsent / len(padding))
	s.mu.Lock()
	for sequence := range count {
		s.observe(daemon.StreamEvent{Type: daemon.EventNote, Origin: "daemon", Text: fmt.Sprintf("%d %s", sequence, padding), Sequence: sequence + 1})
	}
	s.mu.Unlock()
	if a.ctx.Err() != nil || s.io.writer.failure() != nil {
		t.Fatalf("notes ended the adapter: %v", s.io.writer.failure())
	}
	last := fmt.Sprintf("%d %s", count-1, padding)
	dropped := false
	for title := ""; title != last; {
		var data []byte
		select {
		case data = <-backend.written:
		case <-time.After(30 * time.Second):
			t.Fatal("the newest note never arrived")
		}
		for line := range bytes.Lines(data) {
			var message struct {
				Params struct {
					Update struct {
						Title string `json:"title"`
					} `json:"update"`
				} `json:"params"`
			}
			if err := json.Unmarshal(line, &message); err != nil {
				t.Fatal(err)
			}
			title = message.Params.Update.Title
			dropped = dropped || strings.HasPrefix(title, "albedo dropped ")
		}
	}
	if !dropped {
		t.Fatal("nothing said that notices were dropped")
	}
}
