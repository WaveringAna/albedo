// Malformed replay batches must leave callbacks and cursors untouched.
// A controlled peer can inject these faults and unknown events into one stream.
package daemon

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
	"unicode/utf8"

	"albedo/cli/internal/daemon/websocket"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

func TestSessionReplayRejectsWholeBatchAndRetainsCursor(t *testing.T) {
	for _, failure := range []string{"gap", "wrong cursor", "missing sequence", "malformed later event", "invalid invalidate", "changed generation", "malformed generation", "callback"} {
		t.Run(failure, func(t *testing.T) {
			var requests atomic.Int32
			callbackCause := errors.New("consumer stopped")
			conn := uncheckedEventsConnection(t, func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
				if cmd.Type != "session" || cmd.SessionID != "test" {
					t.Errorf("wrong subscription %+v", cmd)
				}
				switch requests.Add(1) {
				case 1:
					stream.Initial("chat")
				case 2:
					if cmd.AfterSeq == nil || *cmd.AfterSeq != 1 || cmd.AfterGeneration != generationA {
						t.Errorf("lost resume cursor %+v", cmd)
					}
					generation := generationA
					cursor := int64(2)
					events := []any{canonicalText(2, "uncommitted")}
					switch failure {
					case "invalid invalidate":
						events = append(events, canonicalEvent("invalidate", 3, map[string]any{"kind": "unknown", "url": "/sessions/test/events"}))
						cursor = 3
					case "gap":
						events = []any{canonicalText(3, "gap")}
						cursor = 3
					case "wrong cursor":
						cursor = 3
					case "missing sequence":
						events = []any{map[string]any{"type": "text", "data": map[string]any{}}}
					case "malformed later event":
						events = append(events, canonicalEvent("status", 3, map[string]any{"phase": false, "run_id": nil, "interrupt_requested": false, "blocking_reason": nil}))
						cursor = 3
					case "changed generation":
						generation = generationB
					case "malformed generation":
						generation = "short"
					}
					stream.Batch(map[string]any{"generation": generation, "cursor": cursor, "events": events})
				case 3:
					if cmd.AfterSeq == nil || *cmd.AfterSeq != 1 {
						t.Errorf("rejected batch committed cursor %+v", cmd)
					}
					stream.Batch(map[string]any{"generation": generationA, "cursor": 2, "events": []any{canonicalText(2, "replayed")}})
				}
			})
			client := NewChatClient(conn, "test")
			var texts []string
			callback := func(event StreamEvent) error {
				if event.Type == EventText {
					if failure == "callback" && event.Text == "uncommitted" {
						return callbackCause
					}
					texts = append(texts, event.Text)
				}
				return nil
			}
			if err := client.Stream(t.Context(), 0, callback); err != nil {
				t.Fatal(err)
			}
			err := client.Stream(t.Context(), 0, callback)
			if err == nil {
				t.Fatal("invalid batch delivered")
			}
			if failure == "callback" && !errors.Is(err, callbackCause) {
				t.Fatalf("callback cause lost %v", err)
			}
			if err = client.Stream(t.Context(), 0, callback); err != nil {
				t.Fatal(err)
			}
			if strings.Join(texts, ",") != "hello,replayed" {
				t.Fatalf("partial invalid batch reached client: %v", texts)
			}
		})
	}
}

func TestSessionUnknownEventsAdvanceCursorAndCancellationClearsIt(t *testing.T) {
	var requests atomic.Int32
	conn := uncheckedEventsConnection(t, func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
		switch requests.Add(1) {
		case 1:
			stream.Initial("chat")
			stream.Batch(map[string]any{"generation": generationA, "cursor": 2, "events": []any{canonicalEvent("future", 2, map[string]any{})}})
		case 2:
			if cmd.AfterSeq == nil || *cmd.AfterSeq != 2 {
				t.Errorf("unknown event cursor lost: %+v", cmd)
			}
			stream.Batch(map[string]any{"generation": generationA, "cursor": 3, "events": []any{canonicalText(3, "cancel")}})
		case 3:
			if cmd.AfterSeq != nil {
				t.Errorf("cancelled lifetime resumed: %+v", cmd)
			}
			stream.Initial("chat")
		}
	})
	client := NewChatClient(conn, "test")
	if err := client.Stream(t.Context(), 0, func(StreamEvent) error { return nil }); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	_ = client.Stream(ctx, 0, func(StreamEvent) error { cancel(); return context.Canceled })
	if err := client.Stream(t.Context(), 0, func(StreamEvent) error { return nil }); err != nil {
		t.Fatal(err)
	}
}

func TestSessionResetPrecedesLiveUpdates(t *testing.T) {
	status := func(detail string) map[string]any {
		return map[string]any{
			"phase": "idle", "run_id": nil, "interrupt_requested": false,
			"blocking_reason": map[string]any{"code": "inputs_blocked", "detail": detail},
		}
	}
	snapshot := canonicalSession("test", generationA, 0)
	snapshot["status"] = status("provider disabled")
	snapshot["current_progress"] = []any{canonicalProgress("progress-a")}
	conn := uncheckedEventsConnection(t, func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		stream.Batch(map[string]any{"generation": generationA, "cursor": 2, "snapshot": snapshot, "events": []any{
			map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}},
			canonicalEvent("tool_progress", 1, map[string]any{"progress": nil}),
			canonicalEvent("status", 2, status("workspace unavailable")),
		}})
	})
	var progress []bool
	var blockers []string
	var reason ResetReason
	err := NewChatClient(conn, "test").Stream(t.Context(), 0, func(event StreamEvent) error {
		if event.Type == EventReset {
			reason = event.Reset
			if event.Snapshot != nil {
				blockers = append(blockers, event.Snapshot.Status.BlockingReason)
			}
		}
		if event.Type == EventToolProgress {
			progress = append(progress, event.Progress != nil)
		}
		if event.Type == "status" && event.Status != nil {
			blockers = append(blockers, event.Status.BlockingReason)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(progress, []bool{true, false}) {
		t.Fatalf("reset restored stale progress: %v", progress)
	}
	if !slices.Equal(blockers, []string{"provider disabled", "workspace unavailable"}) {
		t.Fatalf("block reasons out of order or lost: %q", blockers)
	}
	// the chat keeps its notices across a subscription's first reset
	if reason != "initial" {
		t.Fatalf("reset reason %q, want initial", reason)
	}
}

func TestProgressOverflowIsRejectedBeforeCallbacks(t *testing.T) {
	conn := uncheckedEventsConnection(t, func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		events := []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}
		for i := range 33 {
			events = append(events, canonicalEvent("tool_progress", int64(i+1), map[string]any{"progress": canonicalProgress(strconv.Itoa(i))}))
		}
		events = append(events, canonicalEvent("tool_progress", 34, map[string]any{"progress": nil}))
		stream.Batch(map[string]any{"generation": generationA, "cursor": 34, "snapshot": canonicalSession("test", generationA, 0), "events": events})
	})
	calls := 0
	err := NewChatClient(conn, "test").Stream(t.Context(), 0, func(StreamEvent) error { calls++; return nil })
	if err == nil || calls != 0 {
		t.Fatalf("intermediate overflow delivered: %v calls=%d", err, calls)
	}
}

// The daemon that restarts under a client is often an older build than the
// client, and older daemons end a stream with a daemon_unavailable failure
// batch while they shut down. The e2e suites run one build on both sides, so
// only this test sends that batch.
func TestFailureBatchFromStoppingDaemonIsTransient(t *testing.T) {
	for code, want := range map[string]StreamFailureKind{
		"daemon_unavailable":  StreamTransient,
		"daemon_stopping":     StreamTransient,
		"history_unavailable": StreamTerminal,
	} {
		client := NewChatClient(NewConnection(ConnectionSnapshot{Port: 1}, nil), "s")
		wire := `{"generation":"abcdefghijklmnopqrstuv","cursor":3,"events":[{"type":"failure","data":{"code":"` + code + `","detail":"gone"}}]}`
		err := client.handleStreamBatch(context.Background(), []byte(wire), nil, func(StreamEvent) error { return nil })
		var failure *StreamError
		if !errors.As(err, &failure) || failure.Kind != want {
			t.Errorf("%s failure batch: %v, want kind %d", code, err, want)
		}
	}
}

// The event socket's router and transport faults need a controlled peer: a
// real daemon cannot be made to send malformed frames, drop its socket at a
// chosen batch, or outrun one consumer while another keeps up.

// discardConn accepts the stop commands a router writes and counts them.
type discardConn struct {
	net.Conn

	stops   map[string]int
	written chan struct{}
	mu      sync.Mutex
}

func (c *discardConn) Write(p []byte) (int, error) {
	var command map[string]string
	if json.Unmarshal(p[2:], &command) == nil && command["type"] == "stop" {
		c.mu.Lock()
		c.stops[command["key"]]++
		c.mu.Unlock()
		select {
		case c.written <- struct{}{}:
		default:
		}
	}
	return len(p), nil
}
func (c *discardConn) SetWriteDeadline(time.Time) error { return nil }

func (c *discardConn) stopped() map[string]int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return maps.Clone(c.stops)
}

// modelFollow is what the router must have done with one follow's frames.
type modelFollow struct {
	outcome  string // "" while open, then "end", "behind", or a failure code
	queue    []string
	consumed int
	bytes    int
}

// The router delivers each follow's batches in order and in full until the
// follow ends, drops frames for keys it no longer follows, and ends a follow
// whose consumer leaves more than its bound queued, with a stop to the
// daemon. Batches queued before any ending are still consumed.
func TestEventRouterMatchesPerKeyQueueModel(t *testing.T) {
	property.Check(t, func(r *rapid.T) {
		peer := &discardConn{stops: map[string]int{}, written: make(chan struct{}, 3)}
		// The server role leaves stop commands unmasked for the count.
		socket := &eventSocket{ws: websocket.NewConn(peer, nil, false), follows: map[string]*eventFollow{}}
		follows := map[string]*eventFollow{}
		model := map[string]*modelFollow{}
		keys := []string{"1", "2", "3"}
		serial := 0
		route := func(frame string) {
			if err := socket.route([]byte(frame)); err != nil {
				r.Fatalf("route %.80s: %v", frame, err)
			}
		}
		deliver := func(key string, size int) {
			serial++
			batch := fmt.Sprintf(`"%d%s"`, serial, strings.Repeat("x", size))
			route(`{"key":"` + key + `","batch":` + batch + `}`)
			current := model[key]
			if current == nil || current.outcome != "" {
				return
			}
			if len(current.queue)-current.consumed == followQueueBatches || current.bytes+len(batch) > followQueueBytes {
				current.outcome = "behind"
				return
			}
			current.queue = append(current.queue, batch)
			current.bytes += len(batch)
		}
		steps := rapid.IntRange(1, 60).Draw(r, "steps")
		for range steps {
			key := rapid.SampledFrom(keys).Draw(r, "key")
			switch rapid.IntRange(0, 6).Draw(r, "op") {
			case 0:
				if follows[key] == nil {
					follows[key] = &eventFollow{key: key, queue: make(chan []byte, followQueueBatches), done: make(chan struct{})}
					model[key] = &modelFollow{}
					socket.add(follows[key])
				}
			case 1:
				deliver(key, rapid.IntRange(0, 64).Draw(r, "size"))
			case 2:
				// Small batches reach the count bound, large ones the byte bound.
				size, most := rapid.IntRange(0, 8).Draw(r, "small"), followQueueBatches+2
				if rapid.Bool().Draw(r, "large") {
					size, most = rapid.IntRange(900_000, websocket.MessageLimit-64).Draw(r, "large size"), 6
				}
				for range rapid.IntRange(1, most).Draw(r, "burst") {
					deliver(key, size)
				}
			case 3:
				route(`{"key":"` + key + `","end":true}`)
				if current := model[key]; current != nil && current.outcome == "" {
					current.outcome = "end"
				}
			case 4:
				code := rapid.SampledFrom([]string{"session_not_found", "follow_limit"}).Draw(r, "code")
				route(`{"key":"` + key + `","failure":{"code":"` + code + `","detail":"refused"}}`)
				if current := model[key]; current != nil && current.outcome == "" {
					current.outcome = code
				}
			case 5:
				route(`{"type":"pong"}`)
			case 6:
				current := model[key]
				if current == nil || current.consumed == len(current.queue) {
					continue
				}
				batch, err := follows[key].next(context.Background())
				if string(batch) != current.queue[current.consumed] || err != nil {
					r.Fatalf("follow %s consumed %.20q, %v; want %.20q", key, batch, err, current.queue[current.consumed])
				}
				follows[key].queued.Add(-int64(len(batch)))
				current.bytes -= len(batch)
				current.consumed++
			}
		}
		// Wait for the stop writes expected by the model before checking which
		// follows were stopped.
		deadline := time.After(time.Second)
		for _, current := range model {
			if current.outcome == "behind" {
				select {
				case <-peer.written:
				case <-deadline:
					r.Fatal("the socket did not send all expected stop commands")
				}
			}
		}
		for key, current := range model {
			want := 0
			if current.outcome == "behind" {
				want = 1
			}
			if got := peer.stopped()[key]; got != want {
				r.Fatalf("follow %s (%s) sent %d stops, want %d", key, current.outcome, got, want)
			}
		}
		// A follow that should have ended but did not fails here, not hangs.
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		for key, current := range model {
			follow := follows[key]
			for _, want := range current.queue[current.consumed:] {
				batch, err := follow.next(ctx)
				if string(batch) != want || err != nil {
					r.Fatalf("follow %s drained %.20q, %v; want %.20q", key, batch, err, want)
				}
			}
			if current.outcome == "" {
				select {
				case <-follow.done:
					r.Fatalf("open follow %s ended: %v", key, follow.err)
				default:
				}
				continue
			}
			_, err := follow.next(ctx)
			if !outcomeMatches(current.outcome, err) {
				r.Fatalf("follow %s ended with %v, want %s", key, err, current.outcome)
			}
		}
	})
}

func outcomeMatches(outcome string, err error) bool {
	failure, ok := errors.AsType[*StreamError](err)
	switch outcome {
	case "end":
		return err == nil
	case "behind":
		return ok && failure.Kind == StreamTransient && errors.Is(err, errFollowBehind)
	case "follow_limit":
		api, isAPI := errors.AsType[*APIError](err)
		return ok && failure.Kind == StreamTransient && isAPI && api.Code == outcome
	default:
		api, isAPI := errors.AsType[*APIError](err)
		return ok && failure.Kind == StreamTerminal && isAPI && api.Code == outcome
	}
}

// scriptedDaemon is the daemon end of in-memory event sockets.
type scriptedDaemon struct {
	sockets chan *scriptedSocket
	dials   int
	mu      sync.Mutex
}

type scriptedSocket struct {
	ws       *websocket.Conn
	raw      net.Conn
	commands chan map[string]any
}

func newScriptedConnection(t *testing.T) (*Connection, *scriptedDaemon) {
	t.Helper()
	daemon := &scriptedDaemon{sockets: make(chan *scriptedSocket, 4)}
	conn := NewConnection(ConnectionSnapshot{Port: 1}, nil)
	conn.events.dial = func(context.Context, *endpointBinding) (*websocket.Conn, error) {
		client, server := net.Pipe()
		socket := &scriptedSocket{ws: websocket.NewConn(server, bufio.NewReader(server), false), raw: server, commands: make(chan map[string]any, 256)}
		go func() {
			defer close(socket.commands)
			for {
				message, err := socket.ws.ReadMessage()
				if err != nil {
					return
				}
				var command map[string]any
				if json.Unmarshal(message, &command) != nil {
					t.Errorf("client sent %q", message)
				}
				socket.commands <- command
			}
		}()
		t.Cleanup(func() { _ = server.Close() })
		daemon.mu.Lock()
		daemon.dials++
		daemon.mu.Unlock()
		daemon.sockets <- socket
		return websocket.NewConn(client, bufio.NewReader(client), true), nil
	}
	return conn, daemon
}

func (d *scriptedDaemon) socket(t *testing.T) *scriptedSocket {
	t.Helper()
	select {
	case socket := <-d.sockets:
		return socket
	case <-time.After(10 * time.Second):
		t.Fatal("client never dialed")
		return nil
	}
}

func (s *scriptedSocket) command(t *testing.T) map[string]any {
	t.Helper()
	select {
	case command := <-s.commands:
		return command
	case <-time.After(10 * time.Second):
		t.Fatal("client sent no command")
		return nil
	}
}

func (s *scriptedSocket) send(t *testing.T, key any, batch map[string]any) {
	t.Helper()
	encoded, err := json.Marshal(map[string]any{"key": key, "batch": batch})
	if err != nil {
		t.Fatal(err)
	}
	if err := s.ws.WriteText(encoded); err != nil {
		t.Errorf("send: %v", err)
	}
}

func resetBatch(id string) map[string]any {
	return map[string]any{"generation": generationA, "cursor": 1, "snapshot": canonicalSession(id, generationA, 0), "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}, canonicalText(1, "hello")}}
}

func textBatch(cursor int64) map[string]any {
	return map[string]any{"generation": generationA, "cursor": cursor, "events": []any{canonicalText(cursor, fmt.Sprintf("text %d", cursor))}}
}

var readyBatch = map[string]any{"events": []any{map[string]any{"type": "ready", "data": map[string]any{}}, map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}}

type streamResult struct {
	err   error
	texts []string
}

func streamChat(ctx context.Context, client *ChatClient, block <-chan struct{}) <-chan streamResult {
	done := make(chan streamResult, 1)
	go func() {
		var texts []string
		err := client.Stream(ctx, 0, func(event StreamEvent) error {
			if event.Type == EventText {
				texts = append(texts, event.Text)
				if block != nil {
					<-block
					block = nil
				}
			}
			return nil
		})
		done <- streamResult{err: err, texts: texts}
	}()
	return done
}

func awaitResult(t *testing.T, done <-chan streamResult) streamResult {
	t.Helper()
	select {
	case result := <-done:
		return result
	case <-time.After(10 * time.Second):
		t.Fatal("follow never ended")
		return streamResult{}
	}
}

type eventWaitContext struct {
	context.Context

	onDone func()
}

func (c *eventWaitContext) Done() <-chan struct{} {
	c.onDone()
	return c.Context.Done()
}

func TestCanceledFollowsDoNotSubscribe(t *testing.T) {
	conn, daemon := newScriptedConnection(t)
	started, proceed := make(chan struct{}), make(chan struct{})
	markStarted := sync.OnceFunc(func() { close(started) })
	dial := conn.events.dial
	conn.events.dial = func(ctx context.Context, binding *endpointBinding) (*websocket.Conn, error) {
		markStarted()
		select {
		case <-proceed:
			return dial(ctx, binding)
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}

	active, stop := context.WithCancel(t.Context())
	defer stop()
	first := streamChat(active, NewChatClient(conn, "first"), nil)
	<-started

	queued, cancelQueued := context.WithCancel(t.Context())
	defer cancelQueued()
	waiting := make(chan struct{})
	waiter := streamChat(&eventWaitContext{
		Context: queued,
		onDone:  sync.OnceFunc(func() { close(waiting) }),
	}, NewChatClient(conn, "queued"), nil)
	select {
	case <-waiting:
	case <-time.After(10 * time.Second):
		t.Fatal("queued follow never checked for cancellation")
	}
	cancelQueued()
	result := awaitResult(t, waiter)
	close(proceed)
	if !errors.Is(result.err, context.Canceled) {
		t.Fatalf("queued follow ended with %v, want context canceled", result.err)
	}

	socket := daemon.socket(t)
	if command := socket.command(t); command["session_id"] != "first" {
		t.Fatalf("first subscribe: %v", command)
	}
	reuse, cancelReuse := context.WithCancel(t.Context())
	cancelReuse()
	result = awaitResult(t, streamChat(reuse, NewChatClient(conn, "reuse"), nil))
	if !errors.Is(result.err, context.Canceled) {
		t.Fatalf("follow on existing socket ended with %v, want context canceled", result.err)
	}

	second := streamChat(active, NewChatClient(conn, "second"), nil)
	if command := socket.command(t); command["session_id"] != "second" {
		t.Fatalf("next subscribe: %v, want the second live follow", command)
	}
	stop()
	awaitResult(t, first)
	awaitResult(t, second)
}

// Losing the socket ends every follow on it as transient, and each resumes
// on a new socket from the last batch it fully consumed.
func TestSocketLossResumesEveryFollowFromItsCursor(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		conn, daemon := newScriptedConnection(t)
		clients := map[string]*ChatClient{"a": NewChatClient(conn, "a"), "b": NewChatClient(conn, "b")}
		results := map[string]<-chan streamResult{}
		socket := (*scriptedSocket)(nil)
		keys := map[string]any{}
		for _, id := range []string{"a", "b"} {
			results[id] = streamChat(t.Context(), clients[id], nil)
			if socket == nil {
				socket = daemon.socket(t)
			}
			command := socket.command(t)
			if command["type"] != "session" || command["session_id"] != id || command["after_seq"] != nil {
				t.Fatalf("first subscribe for %s: %v", id, command)
			}
			keys[id] = command["key"]
			socket.send(t, keys[id], resetBatch(id))
		}
		socket.send(t, keys["a"], textBatch(2))
		synctest.Wait()
		if cursor := clients["a"].cursorSequence(); cursor != 2 {
			t.Fatalf("follow did not consume the final batch: cursor %d", cursor)
		}
		_ = socket.raw.Close()
		for id, done := range results {
			result := awaitResult(t, done)
			if failure, ok := errors.AsType[*StreamError](result.err); !ok || failure.Kind != StreamTransient {
				t.Fatalf("follow %s ended with %v, want transient", id, result.err)
			}
		}
		want := map[string]float64{"a": 2, "b": 1}
		for _, id := range []string{"a", "b"} {
			results[id] = streamChat(t.Context(), clients[id], nil)
			if id == "a" {
				socket = daemon.socket(t)
			}
			command := socket.command(t)
			if command["session_id"] != id || command["after_generation"] != generationA || command["after_seq"] != want[id] {
				t.Fatalf("resubscribe for %s lost its cursor: %v", id, command)
			}
		}
		daemon.mu.Lock()
		defer daemon.mu.Unlock()
		if daemon.dials != 2 {
			t.Fatalf("dialed %d sockets, want 2", daemon.dials)
		}
	})
}

func (c *ChatClient) cursorSequence() int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.afterSeq
}

// A malformed daemon frame ends every follow on the socket as a protocol
// failure, and the next follow dials a new socket.
func TestMalformedFrameEndsEveryFollowAsProtocolFailure(t *testing.T) {
	text := func(message string) []byte { return append([]byte{0x81, byte(len(message) & 0x7f)}, message...) }
	for name, frame := range map[string][]byte{
		"not JSON":             text("{x}"),
		"no key":               text(`{"end":true}`),
		"batch and end":        text(`{"key":"1","batch":{},"end":true}`),
		"failure without code": text(`{"key":"1","failure":{"detail":"x"}}`),
		"binary frame":         {0x82, 0x00},
	} {
		t.Run(name, func(t *testing.T) {
			conn, daemon := newScriptedConnection(t)
			chat := streamChat(t.Context(), NewChatClient(conn, "a"), nil)
			socket := daemon.socket(t)
			chatKey := socket.command(t)["key"]
			socket.send(t, chatKey, resetBatch("a"))
			agents := make(chan error, 1)
			go func() {
				agents <- StreamAgents(t.Context(), conn, func([]AgentEvent) error { return nil })
			}()
			socket.send(t, socket.command(t)["key"], readyBatch)
			if _, err := socket.raw.Write(frame); err != nil {
				t.Fatal(err)
			}
			result := awaitResult(t, chat)
			var agentsErr error
			select {
			case agentsErr = <-agents:
			case <-time.After(10 * time.Second):
				t.Fatal("collection follow never ended")
			}
			for _, err := range []error{result.err, agentsErr} {
				if failure, ok := errors.AsType[*StreamError](err); !ok || failure.Kind != StreamProtocol {
					t.Fatalf("follow ended with %v, want a protocol failure", err)
				}
			}
			go func() { _ = StreamAgents(t.Context(), conn, func([]AgentEvent) error { return nil }) }()
			daemon.socket(t)
		})
	}
}

// A consumer that stops reading fills only its own queue: other follows on
// the socket keep receiving, and the slow follow ends after consuming what
// it queued, then resumes from there.
func TestSlowFollowFallsBehindWithoutBlockingOthers(t *testing.T) {
	conn, daemon := newScriptedConnection(t)
	release := make(chan struct{})
	slow := NewChatClient(conn, "slow")
	slowDone := streamChat(t.Context(), slow, release)
	socket := daemon.socket(t)
	slowKey := socket.command(t)["key"]
	socket.send(t, slowKey, resetBatch("slow"))

	fastBatches := make(chan []AgentEvent, 4)
	go func() {
		_ = StreamAgents(t.Context(), conn, func(batch []AgentEvent) error { fastBatches <- batch; return nil })
	}()
	fastKey := socket.command(t)["key"]
	socket.send(t, fastKey, readyBatch)
	<-fastBatches

	// The slow consumer holds its first batch while the daemon sends more
	// than its queue holds.
	last := int64(1)
	for range followQueueBatches + 1 {
		last++
		socket.send(t, slowKey, textBatch(last))
	}
	socket.send(t, fastKey, map[string]any{"events": []any{map[string]any{"type": "invalidate", "data": map[string]any{"urls": []any{"/sessions/fast"}, "session_ids": []any{"fast"}, "scope_dirty": false}}}})
	select {
	case <-fastBatches:
	case <-time.After(10 * time.Second):
		t.Fatal("a slow follow blocked another follow on its socket")
	}
	if stop := socket.command(t); stop["type"] != "stop" || stop["key"] != slowKey {
		t.Fatalf("overflow sent %v, want a stop for the slow follow", stop)
	}
	close(release)
	result := awaitResult(t, slowDone)
	if !errors.Is(result.err, errFollowBehind) {
		t.Fatalf("slow follow ended with %v, want it behind", result.err)
	}
	queued := int64(1 + followQueueBatches)
	if len(result.texts) != int(queued) || slow.cursorSequence() != queued {
		t.Fatalf("slow follow consumed %d texts to cursor %d, want %d", len(result.texts), slow.cursorSequence(), queued)
	}
	streamChat(t.Context(), slow, nil)
	if resume := socket.command(t); resume["after_seq"] != float64(queued) {
		t.Fatalf("slow follow resumed with %v, want cursor %d", resume, queued)
	}
}

// A cell's trace reaches the client as JSON the client validates before
// drawing it; a kind it does not know drops the whole trace, which no daemon
// e2e sees because the daemon passes traces through untouched.

func TestParseToolTraceKeepsEveryKindTheKernelRecords(t *testing.T) {
	trace := ParseToolTrace([]byte(`{"activities":[
		{"kind":"run","target":"go test","ms":1500,"ok":true},
		{"kind":"mcp","target":"fake/echo","ms":3,"ok":false},
		{"kind":"cua","target":"click"},
        {"kind":"artifact","target":"release timeline","artifact":{"id":"abc","version":2}}
	],"changes":[]}`))
	if trace == nil || len(trace.Activities) != 4 {
		t.Fatalf("trace dropped: %+v", trace)
	}
	if run := trace.Activities[0]; run.Ms == nil || *run.Ms != 1500 || run.Ok == nil || !*run.Ok {
		t.Fatalf("run lost its outcome: %+v", run)
	}
	if ParseToolTrace([]byte(`{"activities":[{"kind":"run","target":"x","ms":-1}],"changes":[]}`)) != nil {
		t.Fatal("a negative duration was accepted")
	}
}

// FuzzDecodeChatEvent fuzzes decodeChatEvent across all known event types,
// unknown future types, malformed JSON, invalid UTF-8, duplicate/missing keys,
// and boundary conditions.
func FuzzDecodeChatEvent(f *testing.F) {
	seeds := []string{
		``,
		`null`,
		`[]`,
		`{}`,
		`{"type":"","data":{}}`,
		`{"type":"text","data":null}`,
		`{"type":"text","sequence":0,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}`,
		`{"type":"text","sequence":1,"data":{"run_id":"r1","message_id":"m1","text":"hi","elapsed_ms":12}}`,
		`{"type":"thinking","sequence":2,"data":{"run_id":"r1","message_id":"m2","text":"hmm"}}`,
		`{"type":"reset","data":{"reason":"initial"}}`,
		`{"type":"reset","data":{"reason":"generation_changed"}}`,
		`{"type":"reset","data":{"reason":"replay_unavailable"}}`,
		`{"type":"reset","data":{"reason":"recovery"}}`,
		`{"type":"reset","data":{"reason":"bogus"}}`,
		`{"type":"status","sequence":1,"data":{"phase":"idle","run_id":null,"interrupt_requested":false,"blocking_reason":null}}`,
		`{"type":"status","sequence":1,"data":{"phase":"generating","run_id":"r1","interrupt_requested":true,"blocking_reason":{"code":"x","detail":"d"}}}`,
		`{"type":"input","sequence":1,"data":{"input":{"id":"in1","kind":"chat","state":"queued","order":1,"created_at":"2026-01-01T00:00:00Z","turn":{"id":"t1"}}}}`,
		`{"type":"message","sequence":1,"data":{"entry_id":"e1","position":1,"kind":"assistant","replaces_live_ids":["m1"]}}`,
		`{"type":"message","sequence":1,"data":{"entry_id":"e2","position":2,"kind":"user","replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry_id":"e3","position":3,"kind":"thinking","replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry_id":"e4","position":4,"kind":"tool","replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry_id":"e5","position":5,"kind":"shell_command","replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry_id":"e6","position":6,"kind":"compaction","replaces_live_ids":[]}}`,
		`{"type":"message","sequence":1,"data":{"entry_id":"e7","position":7,"kind":"continuation","replaces_live_ids":[]}}`,
		`{"type":"note","sequence":1,"data":{"entry_id":"e1","origin":"system","text":"hi","mail":null}}`,
		`{"type":"shell_command","sequence":1,"data":{"shell_command":{"id":"sh1","command":"ls","status":"running","output":"","output_bytes":0,"started_at":1}}}`,
		`{"type":"shell_command","sequence":1,"data":{"shell_command":{"id":"sh1","command":"ls","status":"completed","output":"ok","output_bytes":2,"exit_code":0,"history_seq":1,"started_at":1}}}`,
		`{"type":"side_question","sequence":1,"data":{"side_question":{"id":"sq1","question":"why?","status":"running","asked_at":1}}}`,
		`{"type":"side_question","sequence":1,"data":{"side_question":{"id":"sq1","question":"why?","status":"answered","answer":"because","asked_at":1}}}`,
		`{"type":"side_question","sequence":1,"data":{"side_question":{"id":"sq1","question":"why?","status":"failed","error":"boom","asked_at":1}}}`,
		`{"type":"tool_progress","sequence":1,"data":{"progress":null}}`,
		`{"type":"tool_progress","sequence":1,"data":{"progress":{"call_id":"c1","name":"bash","phase":"running","title":"running","preview":{"text":"echo 1","offset_scalars":0}}}}`,
		`{"type":"tool","sequence":1,"data":{"entry_id":"1","position":1,"tool_call_id":"tc1","progress_call_id":"pc1","status":"completed"}}`,
		`{"type":"usage","sequence":1,"data":{"model":"m","prompt_tokens":10,"completion_tokens":5,"total_tokens":15,"observed_at":"2026-01-01T00:00:00Z","cache_fade":[{"at":"2026-01-01T00:05:00Z","cached_tokens":4}]}}`,
		`{"type":"kernel","sequence":1,"data":{"kernel":{"state":"connected","stale":false}}}`,
		`{"type":"glances","sequence":1,"data":{"glances":[{"id":"g1","label":"L","text":"T"}]}}`,
		`{"type":"committed","sequence":1,"data":{"high_water":5,"replaces_live_ids":["m1"],"replaces_all_live":false}}`,
		`{"type":"committed","sequence":1,"data":{"high_water":5,"replaces_live_ids":[""],"replaces_all_live":false}}`,
		`{"type":"turn_completed","sequence":1,"data":{"run_id":"r1","state":"completed","input_ids":["i1"],"input_count":1,"truncated":false}}`,
		`{"type":"turn_completed","sequence":1,"data":{"run_id":"r1","state":"abandoned","input_ids":[],"input_count":0,"truncated":true}}`,
		`{"type":"retry","sequence":1,"data":{"run_id":"r1","attempt":1,"reason":{"code":"rate_limit","detail":"slow"},"delay_ms":500}}`,
		`{"type":"compacted","sequence":1,"data":{"evicted_entries":4,"summary":"short","strategy":"default"}}`,
		`{"type":"error","sequence":1,"data":{"run_id":null,"code":"internal","message":"oops"}}`,
		`{"type":"error","sequence":1,"data":{"run_id":"r1","code":"history_publication_failed","message":"retry"}}`,
		`{"type":"invalidate","sequence":1,"data":{"kind":"session","url":"/sessions/s1"}}`,
		`{"type":"invalidate","sequence":1,"data":{"kind":"extension","url":"//evil.example/x"}}`,
		`{"type":"failure","data":{"code":"boom","detail":"dead"}}`,
		`{"type":"future.event","sequence":1,"data":{"nested":[1,2,3]}}`,
		"{\"type\":\"text\",\"sequence\":1,\"data\":{\"run_id\":\"r\",\"message_id\":\"m\",\"text\":\"\xff\xfe\"}}",
		`{"type":"text","type":"reset","sequence":1,"data":{"reason":"initial"}}`,
	}
	for _, s := range seeds {
		f.Add([]byte(s))
	}

	f.Fuzz(func(t *testing.T, raw []byte) {
		if len(raw) > 64*1024 {
			return
		}
		checkChatEventInvariants(t, raw)
		_ = decodeAPIError(500, raw)
	})
}

func checkChatEventInvariants(t *testing.T, raw []byte) {
	t.Helper()
	ev, ok, err := decodeChatEvent(raw)
	if err != nil {
		if ok || ev != nil {
			t.Fatalf("decodeChatEvent returned non-nil event alongside error %v: %+v", err, ev)
		}
		return
	}
	if !ok {
		return
	}
	if ev.Type == "" {
		t.Fatalf("decodeChatEvent returned empty Type without error: %+v", ev)
	}
	if ev.Type != EventReset && ev.Sequence < 1 {
		t.Fatalf("non-reset event %q accepted with sequence %d", ev.Type, ev.Sequence)
	}

	switch ev.Type {
	case EventReset:
		switch ev.Reset {
		case ResetInitial, ResetGenerationChanged, ResetReplayUnavailable, ResetRecovery:
		default:
			t.Fatalf("invalid reset reason accepted: %q", ev.Reset)
		}
	case EventText:
		if ev.TurnID == "" || ev.MessageID == "" {
			t.Fatalf("live text event missing identity: %+v", ev)
		}
	case EventThinking:
		if ev.EntryID == "" && (ev.TurnID == "" || ev.MessageID == "") {
			t.Fatalf("live thinking event missing identity: %+v", ev)
		}
		if ev.EntryID != "" && ev.Position < 1 {
			t.Fatalf("history thinking event missing position: %+v", ev)
		}
	case EventShellCommand:
		if ev.ShellCommand == nil || ev.ShellCommand.ID == "" || ev.ShellCommand.Command == "" ||
			!utf8.ValidString(ev.ShellCommand.Output) || ev.ShellCommand.OutputBytes < int64(len(ev.ShellCommand.Output)) ||
			ev.ShellCommand.OutputBytes > maxShellOutputBytes {
			t.Fatalf("invalid shell_command accepted: %+v", ev.ShellCommand)
		}
	case EventSideQuestion:
		if ev.SideQuestion == nil || ev.SideQuestion.ID == "" || ev.SideQuestion.Question == "" ||
			len(ev.SideQuestion.Question) > maxSideQuestionBytes || !utf8.ValidString(ev.SideQuestion.Question) ||
			strings.ContainsRune(ev.SideQuestion.Question, 0) || ev.SideQuestion.AskedAt < 0 {
			t.Fatalf("invalid side_question accepted: %+v", ev.SideQuestion)
		}
	case EventToolProgress:
		if len(raw) > 8192 {
			t.Fatalf("oversized tool_progress accepted: %d bytes", len(raw))
		}
		if ev.Progress != nil {
			checkToolProgressInvariants(t, ev.Progress)
		}
	case EventTool:
		if ev.EntryID == "" && (ev.CallID == "" || ev.ProgressCallID == "" || ev.ToolName == "") {
			t.Fatalf("live tool event missing identity: %+v", ev)
		}
		if ev.EntryID != "" && ev.Position < 1 {
			t.Fatalf("history tool event missing position: %+v", ev)
		}
		if ev.ToolTrace != nil {
			checkToolTraceInvariants(t, ev.ToolTrace)
		}
	case EventUsage:
		if ev.Usage == nil {
			t.Fatalf("usage event has nil Usage")
		}
	case EventKernel:
		if ev.Kernel == nil {
			t.Fatalf("kernel event has nil Kernel")
		}
	case EventGlances:
		if len(ev.Glances) > 16 {
			t.Fatalf("glances event exceeded cap: %d", len(ev.Glances))
		}
	case EventCommitted:
		if ev.Seq < 0 || ev.ReplacesLiveIDs == nil || len(ev.ReplacesLiveIDs) > 256 || slices.Contains(ev.ReplacesLiveIDs, "") {
			t.Fatalf("invalid committed event accepted: %+v", ev)
		}
	case EventTurnCompleted:
		if ev.TurnID == "" || ev.SubmissionIDs == nil {
			t.Fatalf("invalid turn_completed accepted: %+v", ev)
		}
		switch ev.Outcome {
		case OutcomeCompleted, OutcomeInterrupted, OutcomeFailed:
		default:
			t.Fatalf("invalid turn outcome accepted: %q", ev.Outcome)
		}
	case EventError:
		if ev.Code == "history_publication_failed" {
			t.Fatalf("history_publication_failed must return an APIError, not a normal event")
		}
	case EventInvalidate:
		if ev.Invalidation == nil || !strings.HasPrefix(ev.Invalidation.URL, "/") || strings.HasPrefix(ev.Invalidation.URL, "//") {
			t.Fatalf("invalid invalidate event accepted: %+v", ev.Invalidation)
		}
		if !slices.Contains([]string{"session", "settings", "catalog", "context", "extension", "compaction"}, ev.Invalidation.Kind) {
			t.Fatalf("invalidate event of an unknown kind accepted: %+v", ev.Invalidation)
		}
	case EventTurnMembership:
		if ev.Receipt == nil || ev.OperationID == "" || ev.TurnID == "" || len(ev.SubmissionIDs) != 1 {
			t.Fatalf("invalid turn_membership event accepted: %+v", ev)
		}
	case EventRetry, EventInterrupted, EventMessage, EventUser, EventNote, EventCompacted:
	default:
		if ev.Type == "status" && (ev.Status == nil || ev.Status.Phase == nil) {
			t.Fatalf("invalid status event accepted: %+v", ev)
		}
		if ev.Type == "input" && (ev.Receipt == nil || ev.OperationID == "") {
			t.Fatalf("invalid input event accepted: %+v", ev)
		}
	}
}

func checkToolProgressInvariants(t *testing.T, p *ToolProgress) {
	t.Helper()
	if p.CallID == "" || p.Name == "" || len(p.Name) > 100 {
		t.Fatalf("invalid ToolProgress identity: %+v", p)
	}
	if p.Phase != "generating" && p.Phase != "running" {
		t.Fatalf("invalid ToolProgress phase: %q", p.Phase)
	}
	if utf8.RuneCountInString(value(p.Title)) > 160 || len(value(p.Title)) > 400 {
		t.Fatalf("ToolProgress title exceeds bounds: runes=%d bytes=%d", utf8.RuneCountInString(value(p.Title)), len(value(p.Title)))
	}
	if p.Preview != nil {
		if p.Preview.OffsetScalars < 0 || utf8.RuneCountInString(p.Preview.Text) > 512 || len(p.Preview.Text) > 2048 {
			t.Fatalf("ToolProgress code preview exceeds bounds: %+v", p.Preview)
		}
	}
}

func checkToolTraceInvariants(t *testing.T, trace *ToolTrace) {
	t.Helper()
	if len(trace.Activities) > 64 || len(trace.Changes) > 16 {
		t.Fatalf("ToolTrace exceeds caps: activities=%d changes=%d", len(trace.Activities), len(trace.Changes))
	}
	for i, act := range trace.Activities {
		switch act.Kind {
		case "read", "search", "list", "run", "web", "display", "mcp", "cua":
		case "artifact":
			if act.Artifact == nil || act.Artifact.ID == "" || act.Artifact.Version < 1 {
				t.Fatalf("activity %d has invalid artifact: %+v", i, act)
			}
		case "skill":
			if act.Skill == nil || act.Target == "" {
				t.Fatalf("activity %d has invalid skill: %+v", i, act)
			}
		default:
			t.Fatalf("activity %d has invalid kind %q", i, act.Kind)
		}
		if utf8.RuneCountInString(act.Target) > 1000 || utf8.RuneCountInString(value(act.Detail)) > 16000 {
			t.Fatalf("activity %d exceeds rune bounds", i)
		}
		if act.Ms != nil && *act.Ms < 0 {
			t.Fatalf("activity %d has negative MS %d", i, *act.Ms)
		}
	}
	snapshotBytes := 0
	for i, ch := range trace.Changes {
		if ch.OldText != nil {
			if len(*ch.OldText) > 128*1024 {
				t.Fatalf("change %d OldText exceeds 128 KiB", i)
			}
			snapshotBytes += len(*ch.OldText)
		}
		if ch.NewText != nil {
			if len(*ch.NewText) > 128*1024 {
				t.Fatalf("change %d NewText exceeds 128 KiB", i)
			}
			snapshotBytes += len(*ch.NewText)
		}
		if snapshotBytes > 256*1024 || utf8.RuneCountInString(ch.Path) > 1000 {
			t.Fatalf("change %d exceeds snapshot or path bounds", i)
		}
		switch ch.Kind {
		case "unavailable":
			if utf8.RuneCountInString(ch.Reason) > 1000 {
				t.Fatalf("change %d Reason exceeds 1000 runes", i)
			}
		case "diff":
			if utf8.RuneCountInString(ch.Diff) > 16000 || ch.Added < 0 || ch.Removed < 0 {
				t.Fatalf("change %d invalid diff: added=%d removed=%d", i, ch.Added, ch.Removed)
			}
		default:
			t.Fatalf("change %d has invalid kind %q", i, ch.Kind)
		}
	}
}

func checkAgentEventInvariants(t *testing.T, raw []byte) {
	t.Helper()
	ev, kind, err := decodeAgentEvent(raw)
	if err != nil {
		if kind != "" || ev != nil {
			t.Fatalf("decodeAgentEvent returned non-nil event alongside error %v: %+v", err, ev)
		}
		return
	}
	if ev == nil {
		return
	}
	switch ev.Type {
	case AgentReady, AgentOverflow, AgentReset, AgentMail, AgentInvalidate:
	case AgentActivity:
		if ev.Session == "" || ev.Cursor == nil || !validGeneration(ev.Cursor.Generation) || ev.Cursor.Sequence < 0 {
			t.Fatalf("invalid AgentActivity identity/cursor: %+v", ev)
		}
		if ev.Status == nil || ev.Activity == nil || len(ev.CurrentProgress) > maxActiveToolProgress {
			t.Fatalf("invalid AgentActivity payload: %+v", ev)
		}
		if len(ev.Activity.Lines) > 12 || ev.Activity.OutputScalars < 0 || ev.Activity.OutputUTF8Bytes < 0 {
			t.Fatalf("invalid AgentActivity lines/counters: %+v", ev.Activity)
		}
		seen := make(map[string]bool, len(ev.CurrentProgress))
		for i := range ev.CurrentProgress {
			p := &ev.CurrentProgress[i]
			if seen[p.CallID] {
				t.Fatalf("duplicate progress CallID %q in AgentActivity", p.CallID)
			}
			seen[p.CallID] = true
			checkToolProgressInvariants(t, p)
		}
	default:
		t.Fatalf("unexpected AgentEventType %q returned non-nil", ev.Type)
	}
}

// FuzzDecodeParsers fuzzes ParseToolTrace, decodeToolProgressEvent,
// decodeAgentEvent, object, and decodeRequired on arbitrary JSON/byte inputs.
func FuzzDecodeParsers(f *testing.F) {
	seeds := []string{
		``,
		`null`,
		`{}`,
		`[]`,
		`{"activities":[{"kind":"read","target":"a.go","ms":5,"ok":true}],"changes":[{"kind":"diff","path":"a.go","diff":"+x","added":1,"removed":0}]}`,
		`{"activities":[{"kind":"artifact","target":"t","artifact":{"id":"art1","version":1}},{"kind":"skill","target":"s","skill":{"scope":"user","source":"local"}}],"changes":[{"kind":"unavailable","path":"b.go","reason":"binary"}]}`,
		`{"activities":[{"kind":"artifact","target":"t","artifact":{"id":"art1","version":0}}],"changes":[]}`,
		`{"activities":[{"kind":"read","target":"a","ms":-1}],"changes":[]}`,
		`{"call_id":"c1","name":"bash","phase":"generating","title":"t","preview":{"text":"echo","offset_scalars":2}}`,
		`{"call_id":"c1","name":"bash","phase":"invalid"}`,
		`{"type":"ready","data":{}}`,
		`{"type":"reset","data":{"reason":"initial"}}`,
		`{"type":"overflow","data":{}}`,
		`{"type":"failure","data":{"code":"x","detail":"y"}}`,
		`{"type":"invalidate","data":{"urls":["/sessions"],"session_ids":["s1"],"scope_dirty":true}}`,
		`{"type":"activity","data":{"session_id":"s1","cursor":{"generation":"` + generationA + `","sequence":1},"status":{"phase":"idle","run_id":null,"interrupt_requested":false,"blocking_reason":null},"current_progress":[],"activity":{"observed_at":"2026-01-01T00:00:00Z","lines":[{"kind":"assistant","text":"hi"}],"output_scalars":2,"output_utf8_bytes":2}}}`,
		`{"type":"mail","data":{"mail_id":"m1","receiver_session_id":"s2","kind":"note","bytes":10}}`,
		`{"type":"unknown.collection","data":{"k":"v"}}`,
		"{\x00\"bad\":\xff}",
	}
	for _, s := range seeds {
		f.Add([]byte(s))
	}

	f.Fuzz(func(t *testing.T, raw []byte) {
		if len(raw) > 64*1024 {
			return
		}

		if trace := ParseToolTrace(raw); trace != nil {
			checkToolTraceInvariants(t, trace)
		}

		wrapped := slices.Concat([]byte(`{"type":"tool_progress","sequence":1,"data":{"progress":`), raw, []byte(`}}`))
		if event, err := decodeToolProgressEvent(wrapped); err == nil {
			if len(wrapped) > 8192 {
				t.Fatalf("decodeToolProgressEvent accepted a %d-byte event", len(wrapped))
			}
			if event.Progress != nil {
				checkToolProgressInvariants(t, event.Progress)
			}
		}

		checkAgentEventInvariants(t, raw)

		fields, objErr := object(raw)
		if objErr == nil {
			if fields == nil {
				t.Fatalf("object() returned nil map without error for %q", raw)
			}
			if !json.Valid(raw) {
				t.Fatalf("object() accepted invalid JSON %q", raw)
			}
		}

		var target map[string]any
		reqErr := decodeRequired(raw, &target, "type")
		if reqErr == nil {
			if _, hasType := target["type"]; !hasType {
				t.Fatalf("decodeRequired accepted object missing required key 'type': %q", raw)
			}
		} else {
			var fieldErr *responseFieldError
			_ = errors.As(reqErr, &fieldErr)
		}
	})
}

// FuzzHandleStreamBatch fuzzes ChatClient.handleStreamBatch directly to check
// atomicity (failed batches never mutate cursor/generation/progress or deliver
// events), progress bounds, failure batch classification, and panic safety.
func FuzzHandleStreamBatch(f *testing.F) {
	seeds := []string{
		``,
		`null`,
		`[]`,
		`{}`,
		`{"generation":"` + generationA + `","cursor":1,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"tool_progress","sequence":2,"data":{"progress":{"call_id":"c1","name":"run","phase":"running"}}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"tool_progress","sequence":2,"data":{"progress":null}}]}`,
		`{"generation":"` + generationA + `","cursor":3,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}},{"type":"invalidate","sequence":3,"data":{"kind":"session","url":"/sessions/test"}}]}`,
		`{"generation":"` + generationA + `","cursor":3,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}},{"type":"invalidate","sequence":3,"data":{"kind":"bad","url":"//evil"}}]}`,
		`{"generation":"` + generationA + `","cursor":99,"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"daemon_stopping","detail":"bye"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"history_unavailable","detail":"gone"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"","detail":"empty"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"failure","data":{"code":"daemon_stopping","detail":"bye"}},{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"extra"}}]}`,
		`{"generation":"short","cursor":2,"events":[]}`,
		`{"generation":"` + generationB + `","cursor":2,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":-1,"events":[]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":null}`,
		`{"generation":"` + generationA + `","cursor":2,"snapshot":{},"events":[{"type":"text","sequence":2,"data":{"run_id":"r1","message_id":"m1","text":"hi"}}]}`,
		`{"generation":"` + generationA + `","cursor":0,"snapshot":null,"events":[{"type":"reset","data":{"reason":"initial"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"error","sequence":2,"data":{"run_id":"r1","code":"history_publication_failed","message":"retry"}}]}`,
		`{"generation":"` + generationA + `","cursor":2,"events":[{"type":"future_unknown","sequence":2,"data":{"any":123}}]}`,
	}
	for _, s := range seeds {
		f.Add([]byte(s), false)
		f.Add([]byte(s), true)
	}
	snapshot := canonicalSession("test", generationA, 0)
	snapshot["current_progress"] = []any{canonicalProgress("progress-a")}
	resetBatch, err := json.Marshal(map[string]any{
		"generation": generationA,
		"cursor":     1,
		"snapshot":   snapshot,
		"events": []any{
			map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}},
			canonicalText(1, "hello"),
		},
	})
	if err != nil {
		f.Fatal(err)
	}
	f.Add(resetBatch, true)
	f.Add(resetBatch, false)

	f.Fuzz(func(t *testing.T, payload []byte, fresh bool) {
		if len(payload) > 64*1024 {
			return
		}
		client := &ChatClient{agentID: "test", afterSeq: -1}
		if !fresh {
			client.afterSeq = 1
			client.afterGeneration = generationA
			client.progressCallIDs = map[string]struct{}{"existing": {}}
		}
		prevSeq := client.afterSeq
		prevGen := client.afterGeneration
		prevProgress := maps.Clone(client.progressCallIDs)

		delivered := 0
		consumed := 0
		err := client.handleStreamBatch(
			context.Background(),
			payload,
			func() { consumed++ },
			func(StreamEvent) error {
				delivered++
				return nil
			},
		)
		if err != nil {
			if _, ok := errors.AsType[*StreamError](err); !ok {
				t.Fatalf("handleStreamBatch returned non-StreamError %T: %v", err, err)
			}
			if delivered != 0 {
				t.Fatalf("failed batch delivered %d events before failing: %v", delivered, err)
			}
			if consumed != 0 {
				t.Fatalf("failed batch called onBatchConsumed %d times: %v", consumed, err)
			}
			// History publication failures intentionally call ResetStream(); all
			// other failures must preserve the prior cursor and progress state.
			var apiErr *APIError
			if !errors.As(err, &apiErr) || (apiErr.Code != "history_publication_failed" && apiErr.StatusCode != http.StatusNotFound && apiErr.StatusCode != http.StatusGone) {
				if client.afterSeq != prevSeq || client.afterGeneration != prevGen {
					t.Fatalf("failed batch mutated cursor: got (%d, %q), want (%d, %q), err=%v",
						client.afterSeq, client.afterGeneration, prevSeq, prevGen, err)
				}
				if !maps.Equal(client.progressCallIDs, prevProgress) {
					t.Fatalf("failed batch mutated progressCallIDs: got %v, want %v", client.progressCallIDs, prevProgress)
				}
			}
			return
		}

		if consumed != 1 {
			t.Fatalf("successful batch called onBatchConsumed %d times, want 1", consumed)
		}
		if !validGeneration(client.afterGeneration) {
			t.Fatalf("successful batch committed invalid generation %q", client.afterGeneration)
		}
		if client.afterSeq < 0 {
			t.Fatalf("successful batch committed negative cursor %d", client.afterSeq)
		}
		if len(client.progressCallIDs) > maxActiveToolProgress {
			t.Fatalf("successful batch exceeded maxActiveToolProgress: %d", len(client.progressCallIDs))
		}
	})
}

// Hanging handshake refusals and socket loss after delivery require controlled
// peers; real daemon events cannot reliably force these transport boundaries.

type streamCaller struct {
	start func(context.Context, *Connection, func() error) error
	name  string
}

func streamCallers() []streamCaller {
	return []streamCaller{
		{name: "agents", start: func(ctx context.Context, conn *Connection, deliver func() error) error {
			return StreamAgents(ctx, conn, func(_ []AgentEvent) error { return deliver() })
		}},
		{name: "chat", start: func(ctx context.Context, conn *Connection, deliver func() error) error {
			return NewChatClient(conn, "test").Stream(ctx, 0, func(event StreamEvent) error {
				if event.Type == EventText {
					return deliver()
				}
				return nil
			})
		}},
	}
}

func TestStreamAuthenticationRecoveryBeforeDelivery(t *testing.T) {
	for _, caller := range streamCallers() {
		t.Run(caller.name, func(t *testing.T) {
			for _, test := range []struct {
				name, token string
				marked      bool
				requests    int32
			}{
				{name: "changed credentials", token: "new", marked: true, requests: 2},
				{name: "unchanged credentials", token: "old", marked: true, requests: 1},
				{name: "unmarked refusal", token: "new", requests: 1},
			} {
				t.Run(test.name, func(t *testing.T) {
					var requests atomic.Int32
					var deliveries atomic.Int32
					follows := testwire.Events(http.NotFoundHandler(), func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
						if cmd.Auth != "Bearer new" {
							t.Error("stream reused old credentials")
						}
						stream.Initial(caller.name)
					})
					server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
						if request.URL.Path == "/server" {
							_, _ = writer.Write([]byte(readyServer))
							return
						}
						if requests.Add(1) > 1 {
							follows.ServeHTTP(writer, request)
							return
						}
						if test.marked {
							writer.Header().Set("WWW-Authenticate", "Bearer")
							writer.WriteHeader(http.StatusUnauthorized)
						} else {
							writer.WriteHeader(http.StatusForbidden)
						}
						if caller.name == "chat" {
							if test.marked {
								_, _ = writer.Write([]byte(`{"code":"authentication_required"}`))
							} else {
								_, _ = writer.Write([]byte(`{"detail":"denied"}`))
							}
							return
						}
						// The refusal's status must classify it without
						// waiting for a body that never finishes.
						writer.(http.Flusher).Flush()
						<-request.Context().Done()
					}))
					defer server.Close()

					snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: test.token, Version: ProtocolVersion}
					replacement := snapshot
					snapshot.Token = "old"
					conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return replacement, nil })
					defer conn.HTTPClient().CloseIdleConnections()
					ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					streamErr := caller.start(ctx, conn, func() error { deliveries.Add(1); return nil })
					if errors.Is(streamErr, context.DeadlineExceeded) {
						t.Fatalf("stream waited for unfinished refusal body: %v", streamErr)
					}
					if requests.Load() != test.requests {
						t.Fatalf("got %d handshakes, expected %d", requests.Load(), test.requests)
					}
					if test.requests == 2 {
						if streamErr != nil || deliveries.Load() != 1 {
							t.Fatalf("stream failed recovery: %v deliveries=%d", streamErr, deliveries.Load())
						}
					} else {
						failure, ok := errors.AsType[*APIError](streamErr)
						expectedStatus := http.StatusForbidden
						if test.marked {
							expectedStatus = http.StatusUnauthorized
						}
						if !ok || failure.StatusCode != expectedStatus || deliveries.Load() != 0 {
							t.Fatalf("refusal changed: %v deliveries=%d", streamErr, deliveries.Load())
						}
					}
				})
			}
		})
	}
}

func TestAcceptedStreamIsNeverReplayed(t *testing.T) {
	for _, caller := range streamCallers() {
		t.Run(caller.name, func(t *testing.T) {
			for _, failure := range []string{"socket lost", "callback error"} {
				t.Run(failure, func(t *testing.T) {
					var requests atomic.Int32
					var deliveries atomic.Int32
					callbackFailure := errors.New("consumer stopped")
					server := httptest.NewServer(testwire.Events(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
						if request.URL.Path == "/server" {
							_, _ = writer.Write([]byte(readyServer))
							return
						}
						http.NotFound(writer, request)
					}), func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
						requests.Add(1)
						stream.Initial(caller.name)
						if failure == "socket lost" {
							stream.Abort()
						}
					}))
					defer server.Close()
					snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}

					replacement := snapshot
					conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return replacement, nil })
					defer conn.HTTPClient().CloseIdleConnections()
					ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					streamErr := caller.start(ctx, conn, func() error {
						deliveries.Add(1)
						if failure == "callback error" {
							return callbackFailure
						}
						return nil
					})
					if failure == "callback error" && !errors.Is(streamErr, callbackFailure) {
						t.Fatalf("callback failure lost: %v", streamErr)
					}
					if failed, ok := errors.AsType[*StreamError](streamErr); failure == "socket lost" && (!ok || failed.Kind != StreamTransient) {
						t.Fatalf("socket loss is not transient: %v", streamErr)
					}
					if requests.Load() != 1 || deliveries.Load() != 1 {
						t.Fatalf("accepted stream replayed: requests=%d deliveries=%d", requests.Load(), deliveries.Load())
					}
				})
			}
		})
	}
}

// A session stream commits its cursor batch by batch: a batch that breaks
// any rule (sequence gap, cursor that is not its last event, an event with
// no sequence or a malformed body, a changed or malformed generation, or a
// callback that fails) is rejected whole. None of its events reach the
// client, the cursor stays at the last valid batch, and the next stream
// resumes from there. This generates runs of valid batches with one broken
// batch, or none, at the end; the eight named cases of
// TestSessionReplayRejectsWholeBatchAndRetainsCursor stay as examples.
func TestSessionStreamCommitsOnlyWholeValidBatches(t *testing.T) {
	breaks := []string{"", "gap", "wrong cursor", "missing sequence", "malformed later event", "changed generation", "malformed generation", "callback"}
	property.Check(t, func(r *rapid.T) {
		sizes := rapid.SliceOfN(rapid.IntRange(1, 3), 0, 5).Draw(r, "batches")
		broken := rapid.SampledFrom(breaks).Draw(r, "break")
		brokenSize := rapid.IntRange(1, 3).Draw(r, "broken size")

		// The model: texts the client must see and the cursor it must resume from.
		var want []string
		cursor := int64(1)
		var batches []map[string]any
		for index, size := range sizes {
			var events []any
			for n := range size {
				cursor++
				text := fmt.Sprintf("b%d-%d", index, n)
				events = append(events, canonicalText(cursor, text))
				want = append(want, text)
			}
			batches = append(batches, map[string]any{"generation": generationA, "cursor": cursor, "events": events})
		}
		committed := cursor
		failing := ""
		if broken != "" {
			generation := generationA
			next := committed
			var events []any
			for n := range brokenSize {
				next++
				text := fmt.Sprintf("broken-%d", n)
				if n == 0 {
					failing = text
				}
				events = append(events, canonicalText(next, text))
			}
			last := next
			switch broken {
			case "gap":
				events[0] = canonicalText(committed+2, failing)
				if brokenSize == 1 {
					last = committed + 2
				}
			case "wrong cursor":
				last = next + 1
			case "missing sequence":
				events[len(events)-1] = map[string]any{"type": "text", "data": map[string]any{}}
			case "malformed later event":
				next++
				events = append(events, canonicalEvent("status", next, map[string]any{"phase": false, "run_id": nil, "interrupt_requested": false, "blocking_reason": nil}))
				last = next
			case "changed generation":
				generation = generationB
			case "malformed generation":
				generation = "short"
			}
			batches = append(batches, map[string]any{"generation": generation, "cursor": last, "events": events})
		}

		var mu sync.Mutex
		var problems []string
		requests := 0
		conn := uncheckedEventsConnection(t, func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
			mu.Lock()
			requests++
			request := requests
			mu.Unlock()
			switch request {
			case 1:
				stream.Initial("chat")
				for _, batch := range batches {
					stream.Batch(batch)
				}
			default:
				if cmd.AfterSeq == nil || *cmd.AfterSeq != committed || cmd.AfterGeneration != generationA {
					mu.Lock()
					problems = append(problems, fmt.Sprintf("resumed from %+v, want %d", cmd, committed))
					mu.Unlock()
				}
				stream.Batch(map[string]any{"generation": generationA, "cursor": committed + 1, "events": []any{canonicalText(committed+1, "replayed")}})
			}
		})
		client := NewChatClient(conn, "test")
		stop := errors.New("consumer stopped")
		var got []string
		callback := func(event StreamEvent) error {
			if event.Type != EventText {
				return nil
			}
			if broken == "callback" && event.Text == failing {
				return stop
			}
			got = append(got, event.Text)
			return nil
		}
		err := client.Stream(t.Context(), 0, callback)
		if (err != nil) != (broken != "") {
			r.Fatalf("break %q: stream error %v", broken, err)
		}
		if broken == "callback" && !errors.Is(err, stop) {
			r.Fatalf("callback cause lost: %v", err)
		}
		if err := client.Stream(t.Context(), 0, callback); err != nil {
			r.Fatalf("resume: %v", err)
		}
		mu.Lock()
		defer mu.Unlock()
		if len(problems) > 0 {
			r.Fatal(problems)
		}
		want = append(append([]string{"hello"}, want...), "replayed")
		if !slices.Equal(got, want) {
			r.Fatalf("break %q delivered %v, want %v", broken, got, want)
		}
	})
}

// Collection streams must validate whole batches before changing the client view.
// A controlled peer supplies malformed rows and overflowing activity batches.

func TestCollectionReadyOverflowAndAtomicValidation(t *testing.T) {
	for _, bad := range []bool{false, true} {
		t.Run(strconv.FormatBool(bad), func(t *testing.T) {
			conn := uncheckedEventsConnection(t, func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
				if cmd.Type != "sessions" {
					t.Errorf("wrong collection follow type %q", cmd.Type)
				}
				stream.Initial("agents")
				if bad {
					stream.Batch(map[string]any{"events": []any{map[string]any{"type": "mail", "data": map[string]any{"mail_id": "m", "sender_session_id": nil, "sender_label": nil, "receiver_session_id": "s", "kind": "message", "external": false, "answer": false, "notifies": true, "bytes": 1}}, map[string]any{"type": "invalidate", "data": map[string]any{"urls": []any{}, "session_ids": []any{}, "scope_dirty": "false"}}}})
				} else {
					stream.Batch(map[string]any{"events": []any{map[string]any{"type": "overflow", "data": map[string]any{}}}})
				}
			})
			batches := 0
			err := StreamAgents(t.Context(), conn, func([]AgentEvent) error { batches++; return nil })
			expected := 2
			if bad {
				expected = 1
			}
			if err == nil || batches != expected {
				t.Fatalf("collection delivery changed: %v batches=%d", err, batches)
			}
		})
	}
}
