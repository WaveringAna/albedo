// Request pointers and omission can change replay intent after preparation.
// Controlled acknowledgement loss exercises the public API's saved request.
package daemon

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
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

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

func TestSubmissionRecoversRejectedInputWithoutReplay(t *testing.T) {
	var admissions atomic.Int64
	var lookups atomic.Int64
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		id := strings.TrimPrefix(r.URL.Path, "/sessions/s/inputs/")
		if id == r.URL.Path {
			t.Errorf("unexpected input resource %s", r.URL)
			w.WriteHeader(http.StatusNotFound)
			return
		}
		switch r.Method {
		case http.MethodPut:
			admissions.Add(1)
			connection, _, err := w.(http.Hijacker).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			_ = connection.Close()
		case http.MethodGet:
			lookups.Add(1)
			input := canonicalInput("s", id, "message", "pending")
			input["admission"], input["http_status"] = "rejected", http.StatusUnprocessableEntity
			input["accepted_at"], input["acceptance_order"], input["delivery"] = nil, nil, nil
			input["problem"] = map[string]any{"type": "about:blank", "title": "Input refused", "status": http.StatusUnprocessableEntity, "code": "invalid_input", "detail": ""}
			_ = json.NewEncoder(w).Encode(input)
		default:
			t.Errorf("unexpected input method %s", r.Method)
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	})
	text := "rejected once"
	handle, err := NewSubmission("s", SubmissionRequest{Content: &text})
	if err != nil {
		t.Fatal(err)
	}
	_, err = SubmitOperation(t.Context(), conn, handle)
	problem, ok := errors.AsType[*APIError](err)
	if !ok || problem.StatusCode != http.StatusUnprocessableEntity || problem.Code != "invalid_input" || problem.Message != "Input refused" {
		t.Fatalf("lost rejection was not recovered: %v", err)
	}
	if admissions.Load() != 1 || lookups.Load() != 1 {
		t.Fatalf("authoritative rejection replayed: admissions=%d lookups=%d", admissions.Load(), lookups.Load())
	}
}

func TestSubmissionFreezesContentAndOmissionAcrossLostAcknowledgement(t *testing.T) {
	for _, continuation := range []bool{false, true} {
		t.Run(strconv.FormatBool(continuation), func(t *testing.T) {
			var mu sync.Mutex
			var bodies []string
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method == http.MethodGet {
					w.WriteHeader(http.StatusNotFound)
					_, _ = fmt.Fprint(w, `{"type":"about:blank","title":"Input not found","status":404,"code":"input_unknown","detail":"not found"}`)
					return
				}
				body, _ := io.ReadAll(r.Body)
				mu.Lock()
				bodies = append(bodies, string(body))
				first := len(bodies) == 1
				mu.Unlock()
				if first {
					connection, _, err := w.(http.Hijacker).Hijack()
					if err != nil {
						t.Error(err)
						return
					}
					_ = connection.Close()
					return
				}
				var fields map[string]string
				_ = json.Unmarshal(body, &fields)
				id := strings.TrimPrefix(r.URL.Path, "/sessions/s/inputs/")
				if r.Method != http.MethodPut || id == r.URL.Path {
					t.Errorf("wrong admission resource %s %s", r.Method, r.URL)
				}
				w.WriteHeader(http.StatusAccepted)
				_ = json.NewEncoder(w).Encode(canonicalInput("s", id, fields["kind"], "pending"))
			}))
			defer server.Close()
			conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
			content := ""
			request := SubmissionRequest{Content: &content, Type: "user"}
			if continuation {
				request.Content = nil
				request.Type = "continue"
			}
			handle, err := NewSubmission("s", request)
			if err != nil {
				t.Fatal(err)
			}
			content = "changed after preparation"
			_, err = SubmitOperation(t.Context(), conn, handle)
			if err != nil {
				t.Fatal(err)
			}
			mu.Lock()
			defer mu.Unlock()
			if len(bodies) != 2 || bodies[0] != bodies[1] {
				t.Fatalf("recovery changed saved request: %v", bodies)
			}
			var fields map[string]json.RawMessage
			if err = json.Unmarshal([]byte(bodies[0]), &fields); err != nil {
				t.Fatal(err)
			}
			if continuation {
				if _, present := fields["text"]; present {
					t.Fatalf("continuation gained content: %s", bodies[0])
				}
			} else if string(fields["text"]) != `""` {
				t.Fatalf("prepared empty content changed: %s", bodies[0])
			}
			if _, present := fields["submissionId"]; present {
				t.Fatalf("input identity duplicated in body: %s", bodies[0])
			}
		})
	}
}

func TestCompactionRecoversLostAdmissionAndKeepsDomainFailure(t *testing.T) {
	handle, err := NewCompaction("s", "rolling", "")
	if err != nil {
		t.Fatal(err)
	}
	var admissions, lookups atomic.Int64
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/sessions/s/compactions/"+handle.ID() {
			t.Errorf("wrong action identity: %s", r.URL)
		}
		if r.Method == http.MethodPut {
			admissions.Add(1)
			connection, _, hijackErr := w.(http.Hijacker).Hijack()
			if hijackErr != nil {
				t.Error(hijackErr)
				return
			}
			_ = connection.Close()
			return
		}
		if r.Method != http.MethodGet {
			t.Errorf("unexpected method %s", r.Method)
		}
		lookups.Add(1)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"id": handle.ID(), "session_id": "s", "state": "completed",
			"result": map[string]any{
				"state": "failed", "selection_applied": true,
				"effective_strategy": "rolling", "observation": nil,
				"failure": map[string]any{"code": "compaction_failed", "detail": "provider unavailable"},
			},
		})
	})
	receipt, err := SubmitCompaction(t.Context(), conn, handle)
	if err != nil {
		t.Fatal(err)
	}
	if !receipt.Terminal() || receipt.Result == nil || !receipt.Result.Failed() || !receipt.Result.SelectionApplied {
		t.Fatalf("lost partial outcome: %+v", receipt)
	}
	if admissions.Load() != 1 || lookups.Load() != 1 {
		t.Fatalf("action was replayed: puts=%d gets=%d", admissions.Load(), lookups.Load())
	}
}

func TestCompactSessionRetainsUnresolvedAdmission(t *testing.T) {
	var ready atomic.Bool
	var first atomic.Pointer[string]
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		path := r.URL.Path
		first.CompareAndSwap(nil, &path)
		if *first.Load() != path || r.Header.Get("Albedo-Attachment-Token") != testwire.AttachmentToken {
			t.Errorf("unexpected recovery request %s", path)
		}
		if !ready.Load() {
			socket, _, err := w.(http.Hijacker).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			_ = socket.Close()
			return
		}
		if r.Method != http.MethodGet {
			t.Errorf("unexpected replay %s", r.Method)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"id": strings.TrimPrefix(path, "/sessions/s/compactions/"), "session_id": "s", "state": "completed", "result": map[string]any{"state": "unchanged", "selection_applied": false, "effective_strategy": nil, "observation": nil, "failure": nil}})
	})
	if _, err := CompactSession(t.Context(), conn, "s", "rolling", testwire.AttachmentToken); err == nil {
		t.Fatal("expected uncertain admission")
	}
	ready.Store(true)
	if _, err := CompactSession(t.Context(), conn, "s", "rolling", testwire.AttachmentToken); err != nil {
		t.Fatal(err)
	}
}

// Lost or corrupted acknowledgements of receipt-backed mutations: a session
// creation, a turn submission, and a sign-in start. The fake daemon is checked
// against docs/openapi.yaml; the fault layer outside it corrupts only the first
// admission response, after the fake has recorded the effect, so each case
// tests loss that follows execution.

const (
	ackDrop        = "drop"
	ackHideReceipt = "drop and hide the receipt once"
	ackTruncate    = "truncate"
	ackUnavailable = "unavailable"
	ackEmpty       = "empty"
	ackMalformed   = "malformed"
	ackMissing     = "missing fields"
	ackNegative    = "negative"
	ackWrongStatus = "wrong status"
	ackCancel      = "cancel"
	ackExpired     = "drop and expire the receipt"
	ackRejected    = "rejected"
)

// ackFakeDaemon keeps each admitted resource by ID, answers a repeated
// admission the way the daemon does, and records every request it reaches.
type ackFakeDaemon struct {
	mu    sync.Mutex
	fault string
	// standardOnly stores every creation as Standard, the way another
	// intent that won the same session ID would be stored.
	standardOnly bool
	admitted     chan struct{}
	faulted      bool
	hidden       bool
	effects      map[string]json.RawMessage
	rejected     map[string]bool
	requests     []string
	admission    []string
}

func (fake *ackFakeDaemon) reset(fault string) {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	fake.fault, fake.faulted, fake.hidden = fault, false, false
	fake.requests, fake.admission = nil, nil
	fake.admitted = make(chan struct{}, 1)
}

func (fake *ackFakeDaemon) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if r.Method == http.MethodPut {
		fake.admission = append(fake.admission, r.URL.Path+" "+string(body))
	}
	segments := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	switch {
	case len(segments) == 2 && segments[0] == "sessions":
		fake.session(w, r, segments[1], body)
	case len(segments) == 4 && segments[2] == "inputs":
		fake.input(w, r, segments[1], segments[3])
	case len(segments) == 3 && segments[1] == "logins":
		fake.login(w, r, segments[2], body)
	default:
		testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
	}
}

func writeJSON(w http.ResponseWriter, v any) {
	encoded, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	_, _ = w.Write(append(encoded, '\n'))
}

func (fake *ackFakeDaemon) session(w http.ResponseWriter, r *http.Request, id string, body []byte) {
	decision := func(status int) map[string]any {
		return map[string]any{
			"type": "about:blank", "title": "Rejected", "status": status, "code": "unknown_provider", "detail": "unknown provider",
			"decision": map[string]any{"kind": "creation", "session_id": id, "admission": "rejected", "http_status": status, "creation": nil, "decided_at": "2026-10-03T00:00:00Z", "deleted_at": nil},
		}
	}
	if fake.rejected[id] {
		w.Header().Set("Content-Type", "application/problem+json")
		w.WriteHeader(http.StatusBadRequest)
		writeJSON(w, decision(http.StatusBadRequest))
		return
	}
	stored, exists := fake.effects[id]
	if r.Method == http.MethodPut {
		if exists {
			testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "the session exists")
			return
		}
		if fake.fault == ackRejected {
			fake.rejected[id] = true
			w.Header().Set("Content-Type", "application/problem+json")
			w.WriteHeader(http.StatusBadRequest)
			writeJSON(w, decision(http.StatusBadRequest))
			return
		}
		var submitted map[string]any
		_ = json.Unmarshal(body, &submitted)
		if fake.standardOnly {
			delete(submitted, "cyber_access")
		}
		for _, key := range []string{"name", "provider_profile", "model", "effort"} {
			if _, present := submitted[key]; !present {
				submitted[key] = nil
			}
		}
		var err error
		stored, err = json.Marshal(submitted)
		if err != nil {
			panic(err)
		}
		fake.effects[id] = stored
		w.WriteHeader(http.StatusCreated)
	} else if !exists {
		testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "no such session")
		return
	}
	session := testwire.Session(id, testwire.GenerationA, 0)
	session["creation"] = map[string]any{"submitted": stored, "resolved": map[string]any{"workspace": "/work", "provider_profile": nil, "model": nil, "effort": nil}}
	w.Header().Set("ETag", `"revision-a"`)
	writeJSON(w, session)
}

func (fake *ackFakeDaemon) input(w http.ResponseWriter, r *http.Request, session, id string) {
	key := session + "/" + id
	if _, exists := fake.effects[key]; !exists {
		if r.Method != http.MethodPut {
			testwire.WriteProblem(w, http.StatusNotFound, "input_unknown", "no such input")
			return
		}
		fake.effects[key] = json.RawMessage(`{}`)
	}
	if r.Method == http.MethodPut {
		w.WriteHeader(http.StatusAccepted)
	}
	writeJSON(w, testwire.Input(session, id, "message", "pending"))
}

func (fake *ackFakeDaemon) login(w http.ResponseWriter, r *http.Request, id string, body []byte) {
	if _, exists := fake.effects[id]; !exists {
		if r.Method != http.MethodPut {
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "no such login")
			return
		}
		fake.effects[id] = body
		w.Header().Set("ETag", `"login-a"`)
		w.WriteHeader(http.StatusCreated)
	} else {
		w.Header().Set("ETag", `"login-a"`)
	}
	var request struct {
		Provider string `json:"provider"`
	}
	_ = json.Unmarshal(fake.effects[id], &request)
	writeJSON(w, map[string]any{"id": id, "provider": request.Provider, "url": "https://provider.example/authorize", "expires_at": "2026-10-04T00:00:00Z", "state": "waiting", "instructions": nil, "progress": "Waiting", "accounts": []any{}, "failure": nil})
}

// faults corrupts the first admission acknowledgement after the checked fake
// has answered it, and hides or expires the receipt lookup when asked.
func (fake *ackFakeDaemon) faults(checked http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fake.mu.Lock()
		fault := fake.fault
		lookup := r.Method == http.MethodGet && r.URL.Path != "/server"
		hide := lookup && fault == ackHideReceipt && fake.faulted && !fake.hidden
		expire := lookup && fault == ackExpired && fake.faulted
		first := r.Method == http.MethodPut && !fake.faulted
		if r.URL.Path != "/server" {
			fake.requests = append(fake.requests, r.Method+" "+r.URL.Path)
		}
		if hide {
			fake.hidden = true
		}
		if first {
			fake.faulted = true
		}
		admitted := fake.admitted
		fake.mu.Unlock()
		switch {
		case hide:
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown")
			return
		case expire:
			testwire.WriteProblem(w, http.StatusGone, "creation_expired", "expired")
			return
		case !first || fault == "" || fault == ackRejected:
			checked.ServeHTTP(w, r)
			return
		}
		recorded := httptest.NewRecorder()
		checked.ServeHTTP(recorded, r)
		admitted <- struct{}{}
		body, status := recorded.Body.Bytes(), recorded.Code
		switch fault {
		case ackDrop, ackHideReceipt, ackExpired:
			if socket, _, err := w.(http.Hijacker).Hijack(); err == nil {
				_ = socket.Close()
			}
		case ackTruncate:
			w.Header().Set("Content-Length", strconv.Itoa(len(body)+1))
			w.WriteHeader(status)
			_, _ = w.Write(body[:len(body)/2])
		case ackUnavailable:
			http.Error(w, "acknowledgement unavailable", http.StatusServiceUnavailable)
		case ackEmpty:
			w.WriteHeader(status)
		case ackMalformed:
			w.WriteHeader(status)
			_, _ = w.Write([]byte("{"))
		case ackMissing:
			w.WriteHeader(status)
			_, _ = w.Write([]byte("{}"))
		case ackNegative:
			w.WriteHeader(status)
			_, _ = w.Write([]byte(`{"admission":"accepted","http_status":false}`))
		case ackWrongStatus:
			if status == http.StatusCreated {
				status = http.StatusAccepted
			} else {
				status = http.StatusCreated
			}
			w.WriteHeader(status)
			_, _ = w.Write(body)
		case ackCancel:
			<-r.Context().Done()
		}
	})
}

func newAckFakeDaemon(t *testing.T) (*ackFakeDaemon, *Connection) {
	t.Helper()
	checker, err := testwire.NewChecker()
	if err != nil {
		t.Fatal(err)
	}
	fake := &ackFakeDaemon{effects: map[string]json.RawMessage{}, rejected: map[string]bool{}, admitted: make(chan struct{}, 1)}
	server := httptest.NewServer(fake.faults(checker.Handler(serverResource(fake.serve))))
	t.Cleanup(func() {
		for _, failure := range checker.Failures() {
			t.Errorf("OpenAPI: %v", failure)
		}
	})
	t.Cleanup(server.Close)
	return fake, attachFake(t, server)
}

// Whatever happens to the first acknowledgement, the operation resolves to
// the one admitted resource. Every admission it sends names the same resource
// with the same frozen body, it sends at most two, and a receipt the daemon
// cannot find yet replays the original intent once rather than inventing one.
func TestLostAcknowledgementResolvesTheOneAdmittedEffect(t *testing.T) {
	fake, conn := newAckFakeDaemon(t)
	kinds := []string{"creation", "submission", "sign-in"}
	faults := []string{ackDrop, ackHideReceipt, ackTruncate, ackUnavailable, ackEmpty, ackMalformed, ackMissing, ackNegative, ackWrongStatus}
	property.Check(t, func(r *rapid.T) {
		kind := rapid.SampledFrom(kinds).Draw(r, "kind")
		fault := rapid.SampledFrom(faults).Draw(r, "fault")
		fake.reset(fault)
		var identity string
		var err error
		switch kind {
		case "creation":
			var handle *OperationHandle
			handle, err = NewCreation(CreateSessionRequest{Workspace: "/work"})
			if err != nil {
				r.Fatal(err)
			}
			identity = handle.ID()
			var created Session
			created, err = CreateSessionOperation(context.Background(), conn, handle)
			if err == nil && created.ID != identity {
				r.Fatalf("recovered session %s, admitted %s", created.ID, identity)
			}
		case "submission":
			text := "exactly one uncertain turn"
			var handle *OperationHandle
			handle, err = NewSubmission("s", SubmissionRequest{Content: &text})
			if err != nil {
				r.Fatal(err)
			}
			identity = handle.ID()
			var sent SendResult
			sent, err = SubmitOperation(context.Background(), conn, handle)
			if err == nil && sent.OperationID != identity {
				r.Fatalf("recovered input %s, admitted %s", sent.OperationID, identity)
			}
		case "sign-in":
			identity = "login-" + strconv.Itoa(rapid.IntRange(0, 1<<30).Draw(r, "login"))
			var started StartedSignIn
			started, err = StartSignInWithID(context.Background(), conn, identity, "provider", "", nil)
			if err == nil && started.ID != identity {
				r.Fatalf("recovered sign-in %s, admitted %s", started.ID, identity)
			}
		}
		if err != nil {
			r.Fatalf("%s after %s acknowledgement: %v", kind, fault, err)
		}
		fake.mu.Lock()
		defer fake.mu.Unlock()
		if len(fake.admission) == 0 || len(fake.admission) > 2 {
			r.Fatalf("sent %d admissions", len(fake.admission))
		}
		for _, admission := range fake.admission[1:] {
			if admission != fake.admission[0] {
				r.Fatalf("replay changed the admitted intent: %q", fake.admission)
			}
		}
		if !strings.Contains(fake.admission[0], identity) {
			r.Fatalf("admission %q is not resource %s", fake.admission[0], identity)
		}
		if fault == ackHideReceipt && kind != "sign-in" {
			path := strings.Fields(fake.admission[0])[0]
			if want := []string{"PUT " + path, "GET " + path, "PUT " + path, "GET " + path}; kind == "creation" && !slices.Equal(fake.requests, want) {
				r.Fatalf("unknown receipt did not replay the original once: %v", fake.requests)
			}
		}
	})
}

// Cancelling after admission keeps both the cancellation and the operation's
// identity, so the caller can still resolve what the daemon admitted.
func TestCancellationAfterAdmissionKeepsTheUncertainOperation(t *testing.T) {
	fake, conn := newAckFakeDaemon(t)
	fake.reset(ackCancel)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	handle, err := NewCreation(CreateSessionRequest{Workspace: "/work"})
	if err != nil {
		t.Fatal(err)
	}
	result := make(chan error, 1)
	go func() {
		_, createErr := CreateSessionOperation(ctx, conn, handle)
		result <- createErr
	}()
	select {
	case <-fake.admitted:
		cancel()
	case <-time.After(10 * time.Second):
		t.Fatal("creation was not admitted")
	}
	err = <-result
	uncertain, ok := errors.AsType[*UncertainOutcomeError](err)
	if !ok || uncertain.Handle == nil || !errors.Is(err, context.Canceled) {
		t.Fatalf("cancellation lost its cause or operation: %v", err)
	}
	if created, err := ResolveCreation(t.Context(), conn, uncertain.Handle); err != nil || created.ID != handle.ID() {
		t.Fatalf("resolve the admitted creation: %+v %v", created, err)
	}
}

// An expired receipt leaves the outcome uncertain; a rejected creation's
// decision is authoritative and resolves to the same refusal with no session.
func TestCreationReceiptExpiryAndRejection(t *testing.T) {
	fake, conn := newAckFakeDaemon(t)
	fake.reset(ackExpired)
	_, err := CreateSession(t.Context(), conn, CreateSessionRequest{Workspace: "/work"})
	if _, ok := errors.AsType[*UncertainOutcomeError](err); !ok || !IsOperationExpired(err) {
		t.Fatalf("expired receipt: %v", err)
	}

	fake.reset(ackRejected)
	handle, err := NewCreation(CreateSessionRequest{Workspace: "/work", Provider: "missing"})
	if err != nil {
		t.Fatal(err)
	}
	_, err = CreateSessionOperation(t.Context(), conn, handle)
	initial, ok := errors.AsType[*APIError](err)
	if !ok || initial.StatusCode != http.StatusBadRequest {
		t.Fatalf("rejected creation: %v", err)
	}
	created, err := ResolveCreation(t.Context(), conn, handle)
	recovered, ok := errors.AsType[*APIError](err)
	if !ok || recovered.StatusCode != initial.StatusCode || created.ID != "" {
		t.Fatalf("resolve rejected creation: %+v %v", created, err)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if len(fake.admission) != 1 {
		t.Fatalf("rejected creation was replayed: %v", fake.admission)
	}
}

// A hook created without its generated secret in the acknowledgement cannot
// show the secret, so the outcome is uncertain and the creation is not sent
// again. The fake is unchecked because the daemon always returns the secret.
func TestWebhookCreationWithoutItsSecretIsUncertainAndNotReplayed(t *testing.T) {
	var posts atomic.Int32
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/extensions/webhooks/hooks" {
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
		}
		posts.Add(1)
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, `{"resource":{"url":"/extensions/webhooks/hooks/hook-1?view=configuration","etag":"\"hook-revision-1\"","value":{"id":"hook-1","name":"ci","session_id":"s","enabled":true,"signature_header":"x-custom-signature","signature_prefix":"sha256=","revision":"hook-revision-1"}},"notification":{"state":"not_requested","code":null,"detail":null}}`)
	})
	header, prefix := "x-custom-signature", "sha256="
	result, err := CreateWebhook(t.Context(), conn, WebhookCreateRequest{SessionID: "s", Name: "ci", SignatureHeader: &header, SignaturePrefix: &prefix})
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); !uncertain || result != nil || posts.Load() != 1 {
		t.Fatalf("missing secret: result=%+v err=%v posts=%d", result, err, posts.Load())
	}
}

// A lost Daybreak Blue acknowledgement recovers only a Blue session: finding a
// Standard creation at the same ID is a conflict, not the admitted session,
// and the creation is not sent again.
func TestLostBlueAcknowledgementRefusesAStandardSessionAtItsID(t *testing.T) {
	fake, conn := newAckFakeDaemon(t)
	fake.reset(ackDrop)
	fake.standardOnly = true
	_, err := CreateSession(t.Context(), conn, CreateSessionRequest{Workspace: "/work", CyberAccess: "daybreak_blue"})
	if api, ok := errors.AsType[*APIError](err); !ok || api.Code != "creation_conflict" {
		t.Fatalf("a Standard session recovered a Blue creation: %v", err)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if len(fake.admission) != 1 {
		t.Fatalf("conflicting creation was replayed: %v", fake.admission)
	}
}

// Polling a completed action must retain the original deadline and cancellation.
// A controlled peer gates delivery so these boundaries can be exercised reliably.

func TestCompletedActionsRetainTheirDeadlineAndCallerCancellation(t *testing.T) {
	cases := []struct {
		name, path, body string
		status           int
		long             bool
		invoke           func(context.Context, *Connection) error
	}{
		{"reload", "/sessions/s/reload", `{"session":{"state":"applied","loaded_revision":"loaded-current","restart_required":false,"warnings":[],"failure":null},"models":[],"cache_policy":{"state":"refreshed","failure":null}}`, 200, true, func(ctx context.Context, conn *Connection) error {
			_, err := ReloadSession(ctx, conn, "s", ReloadRequest{Target: new("both")})
			return err
		}},
		{"upgrade", "/sessions/s/kernel/upgrade", `{"old_build":null,"new_build":null,"state":"unchanged","stopped_jobs":[],"warnings":[],"failure":null,"old_kernel_id":null,"new_kernel_id":null}`, 200, true, func(ctx context.Context, conn *Connection) error { _, err := UpgradeKernel(ctx, conn, "s"); return err }},

		{"shutdown", "/server/shutdown", `{"instance_id":"instance","state":"draining"}`, 202, false, func(ctx context.Context, conn *Connection) error { return StopDaemon(ctx, conn, false) }},
	}
	for _, test := range cases {
		for _, shorter := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/shorter=%t", test.name, shorter), func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					ctx := t.Context()
					if shorter {
						var cancel context.CancelFunc
						ctx, cancel = context.WithTimeout(ctx, time.Second)
						defer cancel()
					}
					transport := captureTransport{entered: make(chan *http.Request), release: make(chan struct{}), body: test.body, status: test.status}
					conn := NewConnection(ConnectionSnapshot{Port: 12345, Token: "token", Version: ProtocolVersion, InstanceID: "instance"}, nil)
					conn.HTTPClient().Transport = transport
					finished := make(chan error, 1)
					go func() { finished <- test.invoke(ctx, conn) }()
					request := <-transport.entered
					deadline, ok := request.Context().Deadline()
					close(transport.release)
					if err := <-finished; err != nil {
						t.Fatal(err)
					}
					if !ok || request.URL.Path != test.path || request.GetBody != nil {
						t.Fatalf("wrong action transport contract: %s deadline=%t replay=%t", request.URL.Path, ok, request.GetBody != nil)
					}
					if shorter {
						parentDeadline, _ := ctx.Deadline()
						if !deadline.Equal(parentDeadline) {
							t.Fatal("action extended the caller deadline")
						}
					} else if remaining := time.Until(deadline); test.long && remaining < 185*time.Second || !test.long && remaining > 20*time.Second {
						t.Fatalf("action used wrong deadline budget: %s", remaining)
					}
				})
			})
		}
	}
}

// The contract defines stopping a shell command and deleting an extension row
// without a request body. The client sent {} to both, which the daemon
// tolerated but docs/openapi.yaml does not allow.
func TestOperationsWithoutARequestBodySendNone(t *testing.T) {
	const command = "01a0fcea-2b00-7000-8000-000000000001"
	var bodies []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/server" {
			_, _ = io.WriteString(w, testwire.Server)
			return
		}
		body, _ := io.ReadAll(r.Body)
		bodies = append(bodies, r.Method+" "+string(body))
		if r.Method == http.MethodPost {
			_, _ = io.WriteString(w, `{"shell_command":`+strings.Replace(shellFixture, `"status":"completed"`, `"status":"running"`, 1)+`}`)
			return
		}
		_, _ = io.WriteString(w, `{}`)
	}))
	t.Cleanup(server.Close)
	conn, err := Attach(t.Context(), ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	_, _ = NewChatClient(conn, "s").StopShellCommand(t.Context(), command)
	var action PageAction
	if err := json.Unmarshal([]byte(`{"method":"DELETE","path_template":"/extensions/work/items/{id}","path":{"id":{"source":"literal","value":"8"}}}`), &action.Operation); err != nil {
		t.Fatal(err)
	}
	if _, err := ExecutePageAction(t.Context(), conn, PageActionRequest{Action: action}); err != nil {
		t.Fatal(err)
	}
	if len(bodies) != 2 || bodies[0] != "POST " || bodies[1] != "DELETE " {
		t.Fatalf("requests carried bodies: %q", bodies)
	}
}

// A message's pictures and clips go up first as their own bytes under their
// media type, then the message names each upload. Submitting the prepared
// turn again resends the same uploads and the same input, never new ones.
func TestMessageAttachmentsTravelAsUploadsTheMessageNames(t *testing.T) {
	type put struct {
		path, mediaType string
		body            []byte
	}
	var mu sync.Mutex
	var puts []put
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		mu.Lock()
		puts = append(puts, put{r.URL.Path, r.Header.Get("Content-Type"), body})
		mu.Unlock()
		id := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
		switch {
		case strings.HasPrefix(r.URL.Path, "/sessions/s/uploads/"):
			_ = json.NewEncoder(w).Encode(map[string]any{"id": id, "mime_type": r.Header.Get("Content-Type"), "width": 1, "height": 1, "size": len(body), "expires_at": "2026-10-04T00:00:00Z"})
		case strings.HasPrefix(r.URL.Path, "/sessions/s/inputs/"):
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(canonicalInput("s", id, "message", "pending"))
		default:
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
		}
	})
	png, _ := base64.StdEncoding.DecodeString("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")
	clip := []byte("RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x00\x00\x00\x00")
	attachments := []ImageAttachment{
		{Data: base64.StdEncoding.EncodeToString(png), MimeType: ImagePNG, Width: 1, Height: 1, Bytes: len(png)},
		{Data: base64.StdEncoding.EncodeToString(clip), MimeType: "audio/wav", Bytes: len(clip)},
	}
	text := "look and listen"
	handle, err := NewSubmission("s", SubmissionRequest{Content: &text, Images: attachments})
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if result, err := SubmitOperation(t.Context(), conn, handle); err != nil || result.OperationID != handle.ID() {
			t.Fatalf("submit: %+v %v", result, err)
		}
	}
	mu.Lock()
	defer mu.Unlock()
	if len(puts) != 6 || !slices.EqualFunc(puts[:3], puts[3:], func(a, b put) bool { return a.path == b.path && bytes.Equal(a.body, b.body) }) {
		t.Fatalf("the resend changed its requests: %+v", puts)
	}
	for index, want := range [][]byte{png, clip} {
		if !strings.HasPrefix(puts[index].path, "/sessions/s/uploads/") || puts[index].mediaType != attachments[index].MimeType || !bytes.Equal(puts[index].body, want) {
			t.Fatalf("upload %d went up as %s %s", index, puts[index].path, puts[index].mediaType)
		}
	}
	var message struct {
		Images []struct {
			Upload string `json:"upload"`
		} `json:"images"`
	}
	if puts[2].path != "/sessions/s/inputs/"+handle.ID() || json.Unmarshal(puts[2].body, &message) != nil || len(message.Images) != 2 {
		t.Fatalf("the message is %s %s", puts[2].path, puts[2].body)
	}
	for index, image := range message.Images {
		if puts[index].path != "/sessions/s/uploads/"+image.Upload {
			t.Fatalf("the message names %s for upload %s", image.Upload, puts[index].path)
		}
	}
}

// Frozen receipt comparison is a boundary invariant: old Standard receipts
// omit cyber_access, while Blue is immutable. E2E covers lost ACK/conflict;
// these cases exercise null normalization without manufacturing old servers.

func TestCreationIntentKeepsCyberAccessDistinct(t *testing.T) {
	standard := json.RawMessage(`{"kind":"new","workspace":"/tmp/test","name":null,"provider_profile":null,"model":null,"effort":null}`)
	explicitNull := json.RawMessage(`{"kind":"new","workspace":"/tmp/test","name":null,"provider_profile":null,"model":null,"effort":null,"cyber_access":null}`)
	blue := json.RawMessage(`{"kind":"new","workspace":"/tmp/test","name":null,"provider_profile":null,"model":null,"effort":null,"cyber_access":"daybreak_blue"}`)
	if !sameCreationIntent(standard, explicitNull) || !sameCreationIntent(explicitNull, standard) {
		t.Fatal("Standard omission/null differs")
	}
	if sameCreationIntent(standard, blue) || sameCreationIntent(blue, standard) || !sameCreationIntent(blue, blue) {
		t.Fatal("Blue intent is not immutable")
	}
	fork := json.RawMessage(`{"kind":"fork","source_session_id":"source","checkpoint_id":"point","name":null}`)
	invalidFork := json.RawMessage(`{"kind":"fork","source_session_id":"source","checkpoint_id":"point","name":null,"cyber_access":null}`)
	if sameCreationIntent(fork, invalidFork) {
		t.Fatal("normalized a field the daemon does not accept for forks")
	}
}

// The TUI's shell commands reach the daemon only through these four routes.
// A path built without its leading slash once failed every TUI shell request
// while the daemon's own tests passed; the fake checks each exchange against
// the contract, so a route the daemon does not serve fails here.
func TestShellCommandRoutesReachTheDocumentedOperations(t *testing.T) {
	const id = "01a0fcea-2b00-7000-8000-000000000001"
	command := func(status string) map[string]any {
		var exit any
		if status != "running" {
			exit = 130
		}
		return map[string]any{"shell_command": map[string]any{
			"id": id, "command": "printf hi", "status": status, "exit_code": exit, "output": "hi\n", "output_bytes": 3,
			"model_text_bytes": 3, "truncated": false, "error": nil, "history_seq": nil, "delivery": "pending",
		}}
	}
	var mu sync.Mutex
	var seen []string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.Method+" "+r.URL.Path)
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPut:
			_ = json.NewEncoder(w).Encode(command("running"))
		case strings.HasSuffix(r.URL.Path, "/output"):
			_, _ = w.Write([]byte(`{"text":"hi\n","next_offset":3}`))
		case strings.HasSuffix(r.URL.Path, "/stop"):
			_ = json.NewEncoder(w).Encode(command("cancelled"))
		default:
			_ = json.NewEncoder(w).Encode(command("running"))
		}
	})
	client := NewChatClient(conn, "test")
	if admitted, err := client.PutShellCommand(t.Context(), id, "printf hi"); err != nil || admitted.Status != "running" {
		t.Fatalf("put: %+v %v", admitted, err)
	}
	if read, err := client.GetShellCommand(t.Context(), id); err != nil || read.ID != id {
		t.Fatalf("get: %+v %v", read, err)
	}
	if page, err := client.GetShellCommandOutput(t.Context(), id, 0, 65536); err != nil || page.Text != "hi\n" {
		t.Fatalf("output: %+v %v", page, err)
	}
	if stopped, err := client.StopShellCommand(t.Context(), id); err != nil || stopped.Status != "cancelled" {
		t.Fatalf("stop: %+v %v", stopped, err)
	}
	base := "/sessions/test/shell-commands/" + id
	want := []string{"PUT " + base, "GET " + base, "GET " + base + "/output", "POST " + base + "/stop"}
	if !slices.Equal(seen, want) {
		t.Fatalf("requests %v, want %v", seen, want)
	}
}

const shellFixture = `{"id":"01a0fcea-2b00-7000-8000-000000000001","command":"echo hi","status":"completed","exit_code":0,"output":"hi\n","output_bytes":3,"truncated":false,"error":null,"history_seq":42}`

func TestShellCommandStreamEventWireShape(t *testing.T) {
	got, ok, err := decodeChatEvent(json.RawMessage(`{"type":"shell_command","sequence":8,"data":{"shell_command":{"delivery":"included","model_text_bytes":0,` + shellFixture[1:] + `}}`))
	if err != nil {
		t.Fatal(err)
	}
	if !ok || got.Type != EventShellCommand || got.ShellCommand == nil || got.ShellCommand.ID != "01a0fcea-2b00-7000-8000-000000000001" {
		t.Fatalf("decoded shell event: %#v", got)
	}
}

func TestShellCommandCommittedHistoryPart(t *testing.T) {
	parts, err := decodeHistoryParts([]json.RawMessage{json.RawMessage(`{"kind":"json","field":"shell_command","value":` + shellFixture + `}`)})
	if err != nil {
		t.Fatal(err)
	}
	event, err := historyEntryEvent(historyEntry{wire: protocol.HistoryEntry{ID: "entry-id", Position: 42, Kind: "shell_command"}, parts: parts})
	if err != nil {
		t.Fatal(err)
	}
	if event.Type != EventShellCommand || event.ShellCommand == nil || event.Position != 42 {
		t.Fatalf("history projection: %#v", event)
	}
}

// An answer that echoes another question does not confirm this one was asked.
func TestAskSideQuestionRefusesAnotherQuestion(t *testing.T) {
	const id = "0198b2f0-0000-7000-8000-000000000001"
	conn := controlledConnection(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"side_question":{"id":"` + id + `","question":"why?","status":"running","answer":null,"error":null,"asked_at":1,"continuation_session_id":null,"dismissed":false}}`))
	})
	client := NewChatClient(conn, "test")
	if asked, err := client.AskSideQuestion(t.Context(), id, "why?"); err != nil || asked.ID != id {
		t.Fatalf("matching question: %+v %v", asked, err)
	}
	_, err := client.AskSideQuestion(t.Context(), id, "how?")
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); !uncertain {
		t.Fatalf("another question: %v", err)
	}
}

// A malformed side_question event or snapshot field is a protocol failure:
// the client must not render an exchange it cannot trust.
func TestSideQuestionMalformedEventIsProtocolFailure(t *testing.T) {
	for _, data := range []string{
		`{"side_question":{"id":"q1","question":"why?","status":"answered","answer":null,"error":null,"asked_at":1,"continuation_session_id":null,"dismissed":false}}`,
		`{"side_question":{"id":"q1","question":"why?","status":"mystery","answer":null,"error":null,"asked_at":1,"continuation_session_id":null,"dismissed":false}}`,
		`{"side_question":{"id":"","question":"why?","status":"running","answer":null,"error":null,"asked_at":1,"continuation_session_id":null,"dismissed":false}}`,
	} {
		raw := json.RawMessage(`{"type":"side_question","sequence":3,"data":` + data + `}`)
		if _, _, err := decodeChatEvent(raw); err == nil {
			t.Fatalf("malformed side question event decoded without error: %s", data)
		}
	}
}

func TestSideQuestionMalformedSnapshotIsProtocolFailure(t *testing.T) {
	snapshot := testwire.Session("test", testwire.GenerationA, 0)
	snapshot["side_question"] = map[string]any{"id": "q1", "question": "why?", "status": "answered", "answer": nil, "error": nil, "asked_at": 1, "continuation_session_id": nil, "dismissed": false}
	data, err := json.Marshal(snapshot)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := decodeSession(data); err == nil {
		t.Fatal("malformed snapshot side question decoded without error")
	}
}

// Advertised actions must honor bindings, routes, validators, and success statuses.
// A controlled peer supplies declarations the real daemon does not publish.

// The command catalog may add session resources, but that must not let an
// extension page edit another session or broaden access to platform settings.
func TestDeclaredSessionMutationStaysInsideCapturedSession(t *testing.T) {
	var delivered atomic.Int32
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		delivered.Add(1)
		fast := r.Method == http.MethodPatch && r.URL.Path == "/sessions/owner/fast-mode"
		title := r.Method == http.MethodPost && r.URL.Path == "/sessions/owner/title-generation"
		if !fast && !title {
			t.Errorf("unexpected mutation: %s %s", r.Method, r.URL.Path)
		}
		_, _ = io.WriteString(w, `{"message":"fast mode disabled"}`)
	})
	owner := &Session{ID: "owner"}
	for _, scenario := range []struct {
		name, method, route string
		session             *Session
		allowed             bool
	}{
		{"own fast mode", http.MethodPatch, "/sessions/owner/fast-mode", owner, true},
		{"own title", http.MethodPost, "/sessions/owner/title-generation", owner, true},
		{"another title", http.MethodPost, "/sessions/other/title-generation", owner, false},
		{"title without session", http.MethodPost, "/sessions/owner/title-generation", nil, false},
		{"wrong title method", http.MethodPatch, "/sessions/owner/title-generation", owner, false},
		{"other session", http.MethodPatch, "/sessions/other/fast-mode", owner, false},
		{"no captured session", http.MethodPatch, "/sessions/owner/fast-mode", nil, false},
		{"wrong method", http.MethodPost, "/sessions/owner/fast-mode", owner, false},
		{"other session field", http.MethodPatch, "/sessions/owner", owner, false},
		{"platform settings", http.MethodPatch, "/settings", owner, false},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			before := delivered.Load()
			action := PageAction{Operation: protocol.ActionOperation{Method: scenario.method, PathTemplate: scenario.route, ResultSchema: json.RawMessage(`{}`)}}
			_, err := ExecutePageAction(t.Context(), conn, PageActionRequest{Action: action, Session: scenario.session})
			if scenario.allowed {
				if err != nil || delivered.Load() != before+1 {
					t.Fatalf("own edit rejected: %v", err)
				}
			} else if err == nil || delivered.Load() != before {
				t.Fatalf("out-of-scope mutation reached the daemon: %v", err)
			}
		})
	}
}

func TestDeclaredActionRejectsOverlappingBodyBindingsBeforeDelivery(t *testing.T) {
	var delivered atomic.Int32
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		delivered.Add(1)
		_, _ = w.Write([]byte(`{}`))
	})
	for _, body := range []string{
		`{"/a":{"source":"literal","value":{}},"/a/b":{"source":"literal","value":1}}`,
		`{"/a/b":{"source":"literal","value":1},"/a":{"source":"literal","value":{}}}`,
		`{"/a~1b":{"source":"literal","value":{}},"/a~1b/c":{"source":"literal","value":1}}`,
	} {
		var action PageAction
		if err := json.Unmarshal([]byte(`{"method":"POST","path_template":"/extensions/custom/items","body":`+body+`}`), &action.Operation); err != nil {
			t.Fatal(err)
		}
		if _, err := ExecutePageAction(t.Context(), conn, PageActionRequest{Action: action}); err == nil {
			t.Errorf("overlapping body was accepted: %s", body)
		}
	}
	if count := delivered.Load(); count != 0 {
		t.Fatalf("ambiguous actions reached the daemon %d times", count)
	}
}

func TestDeclaredActionDeliversSiblingAndEscapedBodyKeys(t *testing.T) {
	var delivered atomic.Int32
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
			return
		}
		nested, ok := body["a/b"].(map[string]any)
		if !ok || nested["~name"] != "one" || nested["second"] != "two" || body["a"] != "separate" {
			t.Errorf("body bindings changed: %#v", body)
		}
		delivered.Add(1)
		_, _ = w.Write([]byte(`{}`))
	})
	var action PageAction
	if err := json.Unmarshal([]byte(`{"method":"POST","path_template":"/extensions/custom/items","body":{"/a~1b/~0name":{"source":"literal","value":"one"},"/a~1b/second":{"source":"literal","value":"two"},"/a":{"source":"literal","value":"separate"}}}`), &action.Operation); err != nil {
		t.Fatal(err)
	}
	if _, err := ExecutePageAction(t.Context(), conn, PageActionRequest{Action: action}); err != nil {
		t.Fatal(err)
	}
	if delivered.Load() != 1 {
		t.Fatal("valid action was not delivered")
	}
}

// Extension responses can choose either success status without the client
// knowing their URL. An explicit declaration must still detect a lost result.
func TestDeclaredActionHonorsSuccessStatusWithoutRouteGuessing(t *testing.T) {
	for _, scenario := range []struct {
		name      string
		declared  *int64
		response  int
		wantError bool
		wantCalls int32
	}{
		{"default ok", nil, 200, false, 1},
		{"default created", nil, 201, false, 1},
		{"explicit created", new(int64(201)), 201, false, 1},
		{"wrong success", new(int64(201)), 200, true, 1},
		{"unsupported success", new(int64(204)), 204, true, 0},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			var calls atomic.Int32
			conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				w.WriteHeader(scenario.response)
				_, _ = io.WriteString(w, `{}`)
			})
			operation := protocol.ActionOperation{Method: "POST", PathTemplate: "/extensions/custom/items", SuccessStatus: scenario.declared, ResultSchema: json.RawMessage(`{}`)}
			_, err := executeBoundOperation(t.Context(), conn, operation, nil, nil, nil)
			if (err != nil) != scenario.wantError || calls.Load() != scenario.wantCalls {
				t.Fatalf("status handling: %v, deliveries=%d", err, calls.Load())
			}
		})
	}
}

func TestDeclaredActionCapturesRowBindingsAndValidatesResult(t *testing.T) {
	var row PageRow
	if err := json.Unmarshal([]byte(`{"id":"row-a","text":"Task","badge":null,"tone":"plain","detail":null,"resource":{"url":"/extensions/custom/items/row-a","etag":"\"seen\"","value":{"title":"displayed title"}}}`), &row); err != nil {
		t.Fatal(err)
	}
	var field FormField
	_ = json.Unmarshal([]byte(`{"name":"title","label":"Title","type":"text","required":true,"default":"literal","default_binding":{"source":"row","pointer":"/resource/value/title"}}`), &field)
	resolved, err := ResolveFormField(field, &row, nil)
	if err != nil || string(resolved.Default) != `"displayed title"` {
		t.Fatalf("row prefill was lost: %s %v", resolved.Default, err)
	}
	resolved.Required = false
	if cleared, err := ParseActionField(resolved, ""); err != nil || string(cleared) != `""` {
		t.Fatalf("clearing a prefilled text field restored its old value: %s %v", cleared, err)
	}
	field.DefaultBinding.Pointer = "/resource"
	if _, err := ResolveFormField(field, &row, nil); err == nil {
		t.Fatal("object prefill accepted for text field")
	}
	for _, scenario := range []string{"valid", "bad result", "bad schema"} {
		t.Run(scenario, func(t *testing.T) {
			var calls atomic.Int32
			conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if r.Method != http.MethodPatch || r.URL.String() != "/extensions/custom/items/row-a" || r.Header.Get("If-Match") != `"seen"` {
					t.Errorf("displayed binding not captured: %s %s %v", r.Method, r.URL, r.Header)
				}
				var body map[string]any
				_ = json.NewDecoder(r.Body).Decode(&body)
				if len(body) != 1 || body["title"] != "edited title" {
					t.Errorf("optional form field became a write: %v", body)
				}
				if scenario == "bad result" {
					_, _ = io.WriteString(w, `{"saved":"yes"}`)
				} else {
					_, _ = io.WriteString(w, `{"saved":true}`)
				}
			})
			var operation protocol.ActionOperation
			if err := json.Unmarshal([]byte(`{"operation_id":"editCustomItem","method":"PATCH","path_template":"/extensions/custom/items/{id}","path":{"id":{"source":"row","pointer":"/id"}},"query":{},"headers":{"If-Match":{"source":"row","pointer":"/resource/etag"}},"body":{"/title":{"source":"form","pointer":"/title"},"/notes":{"source":"form","pointer":"/notes"}},"result_schema":{"type":"object","required":["saved"],"properties":{"saved":{"type":"boolean"}}}}`), &operation); err != nil {
				t.Fatal(err)
			}
			if scenario == "bad schema" {
				operation.ResultSchema = json.RawMessage(`{"$ref":"https://untrusted.example/schema"}`)
			}
			_, err := executeBoundOperation(t.Context(), conn, operation, &row, map[string]json.RawMessage{"title": json.RawMessage(`"edited title"`)}, nil)
			switch scenario {
			case "valid":
				if err != nil || calls.Load() != 1 {
					t.Fatalf("valid action failed: %v count=%d", err, calls.Load())
				}
			case "bad result":
				if _, uncertain := errors.AsType[*UncertainOutcomeError](err); !uncertain || calls.Load() != 1 {
					t.Fatalf("invalid result lost uncertainty or replayed: %v count=%d", err, calls.Load())
				}
			case "bad schema":
				if err == nil || calls.Load() != 0 {
					t.Fatalf("unresolvable schema caused an effect: %v count=%d", err, calls.Load())
				}
			}
		})
	}
}

// Input commands and HTTP operations are different catalog variants. An input
// must not require a fabricated operation descriptor or use a public dispatcher.

func TestAdvertisedInputCommandUsesChosenInputResource(t *testing.T) {
	command, err := decodeSessionCommand(json.RawMessage(`{"id":"declared","slash_name":"/declared","description":"Run a declared input","arguments":[],"caller_permissions":["client","model"],"delivery":"input","command_id":"extension.command"}`))
	if err != nil {
		t.Fatal(err)
	}
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPut || !strings.HasPrefix(r.URL.Path, "/sessions/s/inputs/") {
			t.Errorf("input command used another contract: %s %s", r.Method, r.URL)
		}
		var body struct {
			Kind      string                     `json:"kind"`
			CommandID string                     `json:"command_id"`
			Arguments map[string]json.RawMessage `json:"arguments"`
		}
		if decodeErr := json.NewDecoder(r.Body).Decode(&body); decodeErr != nil || body.Kind != "command" || body.CommandID != "extension.command" || string(body.Arguments["structured"]) != `{"enabled":true}` {
			t.Errorf("structured input intent changed: %#v %v", body, decodeErr)
		}
		id := strings.TrimPrefix(r.URL.Path, "/sessions/s/inputs/")
		w.WriteHeader(http.StatusAccepted)
		_ = json.NewEncoder(w).Encode(canonicalInput("s", id, "command", "pending"))
	})
	result, err := InvokeDeclaredCommand(t.Context(), conn, Session{ID: "s"}, command, map[string]json.RawMessage{"structured": json.RawMessage(`{"enabled":true}`)})
	if err != nil || !result.Submitted {
		t.Fatalf("declared input was not admitted: %#v %v", result, err)
	}
}

func TestDeclaredReadActionKeepsItsCapturedFilterOnRefresh(t *testing.T) {
	reads := 0
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Errorf("read caused a mutation: %s", r.Method)
		}
		if r.URL.Path == "/sessions/s" {
			_ = json.NewEncoder(w).Encode(canonicalSession("s", generationA, 0))
			return
		}
		if r.URL.String() != "/extensions/custom/items?scope=all" {
			t.Errorf("captured filter was lost: %s", r.URL)
		}
		reads++
		_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{map[string]any{"version": reads, "exact": json.Number("9007199254740993")}}})
	})
	var action PageAction
	if err := json.Unmarshal([]byte(`{"operation_id":"readCustomItems","method":"GET","path_template":"/extensions/custom/items","path":{},"query":{"scope":{"source":"form","pointer":"/scope"}},"headers":{},"body":{},"result_schema":{}}`), &action.Operation); err != nil {
		t.Fatal(err)
	}
	action.Label = "Custom items"
	form := map[string]json.RawMessage{"scope": json.RawMessage(`"all"`)}
	result, err := ExecutePageAction(t.Context(), conn, PageActionRequest{Action: action, Form: form, Session: &Session{ID: "s"}})
	if err != nil || result.Page == nil || !strings.Contains(value(result.Page.Rows[0].Detail), `"version": 1`) || !strings.Contains(value(result.Page.Rows[0].Detail), `9007199254740993`) {
		t.Fatalf("read result was discarded: %#v %v", result, err)
	}
	form["scope"] = json.RawMessage(`"edited"`)
	refreshed, err := RefreshPage(t.Context(), conn, "s", "/custom", result.Page)
	if err != nil || reads != 2 || !strings.Contains(value(refreshed.Rows[0].Detail), `"version": 2`) {
		t.Fatalf("read refresh changed its intent: %#v %v", refreshed, err)
	}
}

// Adjacent arbitrary JSON integers can identify different domain choices and
// tool arguments. A float64 intermediate silently changes the selected value.
