// Malformed server and refresh races need controlled HTTP peers. The real
// daemon E2E verifies attachment and lifecycle behavior with valid server.
package daemon

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"github.com/klauspost/compress/zstd"
	"pgregory.net/rapid"
)

const readyServer = `{"instance_id":"instance-a","protocol":5,"state":"ready","capabilities":{"durable_inputs":1,"session_replay":2,"collection_invalidation":1,"tool_progress":1},"build":"verified-build","digest":"verified-digest","extensions":[],"notices":[]}`

func TestAttachDoesNotRedirectObservedShutdown(t *testing.T) {
	for _, test := range []struct {
		name, instance string
		pid            int
		changed        bool
	}{
		{name: "same daemon", instance: "instance-a", pid: 111},
		{name: "legacy pid omitted", instance: "instance-a"},
		{name: "replacement instance", instance: "instance-b", pid: 111, changed: true},
		{name: "replacement pid", instance: "instance-a", pid: 222, changed: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			var resource map[string]any
			if err := json.Unmarshal([]byte(readyServer), &resource); err != nil {
				t.Fatal(err)
			}
			resource["instance_id"] = test.instance
			if test.pid != 0 {
				resource["pid"] = test.pid
			}
			var shutdowns atomic.Int64
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
				switch request.URL.Path {
				case "/server":
					_ = json.NewEncoder(w).Encode(resource)
				case "/server/shutdown":
					shutdowns.Add(1)
					var body protocol.ShutdownRequest
					if err := json.NewDecoder(request.Body).Decode(&body); err != nil {
						t.Error(err)
					}
					if body.InstanceID != "instance-a" || body.StopKernels == nil || !*body.StopKernels {
						t.Errorf("shutdown changed target or intent: %+v", body)
					}
					w.WriteHeader(http.StatusAccepted)
					_, _ = fmt.Fprint(w, `{"instance_id":"instance-a","state":"draining"}`)
				default:
					t.Errorf("unexpected route %s", request.URL.Path)
				}
			}))
			defer server.Close()
			snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Pid: 111, InstanceID: "instance-a"}
			connection, err := Attach(t.Context(), snapshot, nil)
			if test.changed {
				failure, ok := errors.AsType[*ProtocolError](err)
				if connection != nil || !ok || failure.Code != "target_changed" {
					t.Fatalf("changed daemon attached: %v %v", connection, err)
				}
			} else {
				if err != nil {
					t.Fatal(err)
				}
				defer connection.HTTPClient().CloseIdleConnections()
				if err = StopDaemon(t.Context(), connection, true); err != nil {
					t.Fatal(err)
				}
			}
			want := int64(1)
			if test.changed {
				want = 0
			}
			if shutdowns.Load() != want {
				t.Fatalf("shutdown requests = %d, want %d", shutdowns.Load(), want)
			}
		})
	}
}

func TestAttachValidatesServerIdentityAndRequiredCapabilities(t *testing.T) {
	for _, change := range []struct {
		name, key     string
		value         any
		compatibility bool
	}{
		{"missing identity", "instance_id", nil, false},
		{"zero pid", "pid", 0, false},
		{"negative pid", "pid", -1, false},
		{"oversized pid", "pid", int64(2147483648), false},
		{"non-integer pid", "pid", "1", false},
		{"null pid", "pid", nil, false},
		{"fractional protocol", "protocol", 3.5, false},
		{"unsupported protocol", "protocol", 2, true},
		{"missing capabilities", "capabilities", nil, false},
		{"unsupported capability revision", "capabilities", map[string]any{}, true},
		{"draining daemon", "state", "draining", false},
		{"invalid digest", "digest", 7, false},
	} {
		t.Run(change.name, func(t *testing.T) {
			var resource map[string]any
			_ = json.Unmarshal([]byte(readyServer), &resource)
			resource[change.key] = change.value
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/server" {
					t.Errorf("unexpected route %s", r.URL.Path)
				}
				_ = json.NewEncoder(w).Encode(resource)
			}))
			defer server.Close()
			conn, err := Attach(t.Context(), ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
			if conn != nil || err == nil {
				t.Fatalf("invalid server attached: %v %v", conn, err)
			}
			if change.compatibility {
				if _, ok := errors.AsType[*CompatibilityError](err); !ok {
					t.Fatalf("compatibility cause lost: %v", err)
				}
			}
		})
	}
}

func TestOptionalCapabilitiesPreventRequestsWithoutRepeatedServerReads(t *testing.T) {
	for _, feature := range []struct {
		name string
		run  func(context.Context, *Connection) error
	}{
		{"context", func(ctx context.Context, conn *Connection) error {
			_, err := GetContextSnapshot(ctx, conn, "s")
			return err
		}},
		{"catalog", func(ctx context.Context, conn *Connection) error {
			_, err := GetCapabilityCatalog(ctx, conn, "s")
			return err
		}},
		{"workspace_browsing", func(ctx context.Context, conn *Connection) error {
			_, err := ListFolders(ctx, conn, "/workspace")
			return err
		}},
		{"host_probes", func(ctx context.Context, conn *Connection) error { _, err := WarmHost(ctx, conn, "target"); return err }},
		{"provider_auth", func(ctx context.Context, conn *Connection) error { _, err := SignInList(ctx, conn); return err }},
		{"agent_enquiries", func(ctx context.Context, conn *Connection) error {
			_, err := ReadAgentEnquiry(ctx, conn, "agy")
			return err
		}},
		{"storage_report", func(ctx context.Context, conn *Connection) error { _, err := GetStorageReport(ctx, conn); return err }},
		{"stats", func(ctx context.Context, conn *Connection) error {
			_, err := GetWrapped(ctx, conn, 2026, 0)
			return err
		}},
		{"history_rewind", func(ctx context.Context, conn *Connection) error {
			_, err := RewindSession(ctx, conn, "s", "1", false)
			return err
		}},
	} {
		t.Run(feature.name, func(t *testing.T) {
			var serverReads, requests atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/server" {
					serverReads.Add(1)
					_, _ = w.Write([]byte(readyServer))
					return
				}
				requests.Add(1)
				w.WriteHeader(http.StatusNotFound)
			}))
			t.Cleanup(server.Close)
			conn, err := Attach(t.Context(), ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(conn.HTTPClient().CloseIdleConnections)
			for range 2 {
				if _, ok := errors.AsType[*UpgradeRequiredError](feature.run(t.Context(), conn)); !ok {
					t.Fatal("the missing advertised optional capability was not refused")
				}
			}
			ctx, cancel := context.WithCancel(t.Context())
			cancel()
			if err := feature.run(ctx, conn); !errors.Is(err, context.Canceled) {
				t.Fatalf("caller cancellation was replaced by capability refusal: %v", err)
			}
			if serverReads.Load() != 1 || requests.Load() != 0 {
				t.Fatalf("capability checks issued HTTP requests: server=%d operation=%d", serverReads.Load(), requests.Load())
			}
		})
	}
}

func TestOptionalRecoveryUsesReplacementEndpointCapabilities(t *testing.T) {
	var replacementReads, replacementRequests atomic.Int32
	replacement := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			replacementReads.Add(1)
			_, _ = w.Write([]byte(readyServer))
			return
		}
		replacementRequests.Add(1)
		w.WriteHeader(http.StatusNotFound)
	}))
	t.Cleanup(replacement.Close)
	var originalReads, originalRequests atomic.Int32
	original := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			originalReads.Add(1)
			var resource map[string]any
			_ = json.Unmarshal([]byte(readyServer), &resource)
			resource["capabilities"].(map[string]any)["catalog"] = 1
			_ = json.NewEncoder(w).Encode(resource)
			return
		}
		originalRequests.Add(1)
		w.Header().Set("WWW-Authenticate", "Bearer")
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"type":"about:blank","title":"Unauthorized","status":401,"code":"authentication_required","detail":"expired bearer"}`))
	}))
	t.Cleanup(original.Close)
	next := ConnectionSnapshot{Port: replacement.Listener.Addr().(*net.TCPAddr).Port, Token: "replacement"}
	conn, err := Attach(t.Context(), ConnectionSnapshot{Port: original.Listener.Addr().(*net.TCPAddr).Port, Token: "original"}, func(context.Context) (ConnectionSnapshot, error) { return next, nil })
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	_, err = GetCapabilityCatalog(t.Context(), conn, "s")
	if _, ok := errors.AsType[*UpgradeRequiredError](err); !ok {
		t.Fatalf("replacement capability refusal was lost: %v", err)
	}
	endpoint := conn.Snapshot()
	if endpoint.Port != next.Port || endpoint.Token != next.Token || originalReads.Load() != 1 || originalRequests.Load() != 1 || replacementReads.Load() != 1 || replacementRequests.Load() != 0 {
		t.Fatalf("recovery reused old endpoint capability facts: old=%d/%d new=%d/%d", originalReads.Load(), originalRequests.Load(), replacementReads.Load(), replacementRequests.Load())
	}
}

func TestProbeServerPreservesAuthenticationAndCancellationWithoutRediscovery(t *testing.T) {
	for _, cancelProbe := range []bool{false, true} {
		t.Run(strconv.FormatBool(cancelProbe), func(t *testing.T) {
			entered := make(chan struct{})
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				close(entered)
				if cancelProbe {
					<-r.Context().Done()
					return
				}
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = fmt.Fprint(w, `{"type":"about:blank","title":"Unauthorized","status":401,"code":"authentication_required","detail":"invalid bearer"}`)
			}))
			defer server.Close()
			var rediscoveries atomic.Int32
			conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "old"}, func(context.Context) (ConnectionSnapshot, error) {
				rediscoveries.Add(1)
				return ConnectionSnapshot{}, errors.New("must not rediscover")
			})
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			finished := make(chan error, 1)
			go func() { _, err := ProbeServer(ctx, conn); finished <- err }()
			select {
			case <-entered:
			case <-time.After(30 * time.Second):
				t.Fatal("server request never started")
			}
			if cancelProbe {
				cancel()
			}
			select {
			case err := <-finished:
				if cancelProbe {
					if !errors.Is(err, context.Canceled) {
						t.Fatalf("cancellation lost: %v", err)
					}
				} else {
					failure, ok := errors.AsType[*APIError](err)
					if !ok || failure.StatusCode != http.StatusUnauthorized || failure.Code != "authentication_required" {
						t.Fatalf("authentication lost: %v", err)
					}
				}
			case <-time.After(30 * time.Second):
				t.Fatal("server request ignored cancellation")
			}
			if rediscoveries.Load() != 0 {
				t.Fatal("server probe attempted rediscovery")
			}
		})
	}
}

func TestRefreshGateCancellationAndSuccessfulAttachment(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = fmt.Fprint(w, readyServer)
			return
		}
		if r.Header.Get("Authorization") != "Bearer new" {
			t.Errorf("request used stale credential: %s", r.Header.Get("Authorization"))
		}
		_, _ = fmt.Fprint(w, `{"ok":true}`)
	}))
	defer server.Close()
	entered, release := make(chan struct{}), make(chan struct{})
	var calls atomic.Int32
	candidate := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "new", Version: 99, Build: "unverified"}
	conn := NewConnection(ConnectionSnapshot{Port: candidate.Port, Token: "old"}, func(ctx context.Context) (ConnectionSnapshot, error) {
		calls.Add(1)
		close(entered)
		select {
		case <-release:
			return candidate, nil
		case <-ctx.Done():
			return ConnectionSnapshot{}, ctx.Err()
		}
	})
	defer conn.HTTPClient().CloseIdleConnections()
	finished := make(chan error, 1)
	go func() { finished <- conn.Refresh(t.Context()) }()
	<-entered
	waiting, cancel := context.WithCancel(t.Context())
	cancel()
	if err := conn.Refresh(waiting); !errors.Is(err, context.Canceled) {
		t.Fatalf("refresh wait cancellation lost: %v", err)
	}
	close(release)
	if err := <-finished; err != nil {
		t.Fatal(err)
	}
	if calls.Load() != 1 {
		t.Fatalf("canceled waiter rediscovered: %d", calls.Load())
	}
	endpoint := conn.Snapshot()
	if endpoint.Version != ProtocolVersion || endpoint.Build != "verified-build" || endpoint.Digest != "verified-digest" {
		t.Fatalf("attachment trusted unverified discovery: %+v", endpoint)
	}
	if _, err := conn.binding().requestBytes(t.Context(), &operation{Name: "read", Method: http.MethodGet, Path: "/read", Policy: readRecovery}); err != nil {
		t.Fatal(err)
	}
}

func TestOperationSurfacesRefreshFailureWithoutReplaying(t *testing.T) {
	for _, malformed := range []bool{false, true} {
		t.Run(strconv.FormatBool(malformed), func(t *testing.T) {
			var operations, rediscoveries atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/server" {
					_, _ = fmt.Fprint(w, `{"instance_id":"bad","protocol":5,"capabilities":null}`)
					return
				}
				operations.Add(1)
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = fmt.Fprint(w, `{"type":"about:blank","title":"Unauthorized","status":401,"code":"authentication_required","detail":"invalid bearer"}`)
			}))
			defer server.Close()
			cause := errors.New("discovery inaccessible")
			conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "old"}, func(context.Context) (ConnectionSnapshot, error) {
				rediscoveries.Add(1)
				if !malformed {
					return ConnectionSnapshot{}, cause
				}
				return ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "new"}, nil
			})
			_, err := conn.binding().requestBytes(t.Context(), &operation{Name: "change", Method: http.MethodPost, Path: "/sessions/s/inputs/i", Policy: authRecovery})
			if malformed {
				if _, ok := errors.AsType[*ProtocolError](err); !ok {
					t.Fatalf("server failure hidden: %v", err)
				}
			} else if !errors.Is(err, cause) {
				t.Fatalf("discovery failure hidden: %v", err)
			}
			apiError, ok := errors.AsType[*APIError](err)
			if !ok || apiError.StatusCode != http.StatusUnauthorized || apiError.Code != "authentication_required" {
				t.Fatalf("original authentication failure hidden: %v", err)
			}
			if operations.Load() != 1 || rediscoveries.Load() != 1 || conn.Snapshot().Token != "old" {
				t.Fatalf("failed refresh changed endpoint or replayed: operations=%d rediscoveries=%d token=%s", operations.Load(), rediscoveries.Load(), conn.Snapshot().Token)
			}
		})
	}
}

func TestBuildMismatchStaysQuietOnlyForProvenSameness(t *testing.T) {
	for _, tc := range []struct {
		running, selected BuildIdentity
		want              bool
	}{
		{running: BuildIdentity{Digest: "a"}, selected: BuildIdentity{Digest: "a"}},
		{running: BuildIdentity{Build: "same"}, selected: BuildIdentity{Build: "same"}},
		{running: BuildIdentity{Digest: "a"}, selected: BuildIdentity{Digest: "b"}, want: true},
		{running: BuildIdentity{Build: "x"}, selected: BuildIdentity{Build: "y"}, want: true},
		// Digests outrank labels: identical content is one build even when
		// the labels disagree, and different content is a mismatch even when
		// the labels agree.
		{running: BuildIdentity{Build: "old", Digest: "a"}, selected: BuildIdentity{Build: "new", Digest: "a"}},
		{running: BuildIdentity{Build: "same", Digest: "a"}, selected: BuildIdentity{Build: "same", Digest: "b"}, want: true},
		// Unprovable: one side of each identity is unknown.
		{running: BuildIdentity{Digest: "a"}, selected: BuildIdentity{Build: "y"}, want: true},
		{running: BuildIdentity{Build: "x"}, selected: BuildIdentity{Digest: "b"}, want: true},
		{want: true},
	} {
		if got := BuildMismatch(tc.running, tc.selected); got != tc.want {
			t.Fatalf("BuildMismatch(%+v, %+v) = %v, want %v", tc.running, tc.selected, got, tc.want)
		}
	}
}

// A daemon from another contract still attaches, so `albedo daemon --stop`
// can reach it, but CheckAPI and a refresh onto it refuse it by name instead
// of failing in whichever response first decodes differently.
func TestCheckAPIRefusesAnotherContractButNotAnUnreportedOne(t *testing.T) {
	for _, change := range []struct {
		name    string
		digest  any
		refused bool
	}{
		{"same contract", protocol.APIDigest, false},
		{"daemon predates the digest", nil, false},
		{"other contract", strings.Repeat("0", 64), true},
	} {
		t.Run(change.name, func(t *testing.T) {
			var resource map[string]any
			_ = json.Unmarshal([]byte(readyServer), &resource)
			if change.digest != nil {
				resource["api_digest"] = change.digest
			}
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_ = json.NewEncoder(w).Encode(resource)
			}))
			defer server.Close()
			snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}
			conn, err := Attach(t.Context(), snapshot, func(context.Context) (ConnectionSnapshot, error) { return snapshot, nil })
			if err != nil {
				t.Fatalf("attach for stopping refused: %v", err)
			}
			for _, step := range []struct {
				name string
				err  error
			}{{"check", CheckAPI(conn)}, {"refresh", conn.Refresh(t.Context())}} {
				_, mismatch := errors.AsType[*APIMismatchError](step.err)
				if mismatch != change.refused || (!change.refused && step.err != nil) {
					t.Fatalf("%s: refused=%v, want %v (%v)", step.name, mismatch, change.refused, step.err)
				}
			}
			// A pass-through proxy follows the daemon whatever contract it serves.
			if err := conn.Follow(t.Context()); err != nil {
				t.Fatalf("follow refused: %v", err)
			}
		})
	}
}

// Controlled cancellation and malformed wire batches cannot be forced reliably
// through a scripted provider; these tests exercise the public transport boundaries.

func TestAgentEventsValidateNullableSendersAndBooleanFields(t *testing.T) {
	event, kind, err := decodeAgentEvent(json.RawMessage(`{"type":"mail","data":{"mail_id":"m","sender_session_id":null,"sender_label":null,"receiver_session_id":"s","kind":"message","external":false,"answer":false,"notifies":true,"bytes":2}}`))
	if err != nil || kind != "mail" || event == nil || event.To != "s" {
		t.Fatalf("nullable bus sender rejected: %v", err)
	}
	if _, _, err := decodeAgentEvent(json.RawMessage(`{"type":"invalidate","data":{"urls":[],"session_ids":["s"],"scope_dirty":"false"}}`)); err == nil {
		t.Fatal("malformed bus boolean accepted")
	}
}

// Presence and null differ even when Go would decode both as the same zero.
// A controlled peer can violate these contracts at every nested boundary.
func TestSessionReadValidatesRequiredAndNullableMembers(t *testing.T) {
	for _, scenario := range []struct {
		name   string
		change func(map[string]any)
		valid  bool
	}{
		{"required nullable omitted", func(session map[string]any) { delete(session, "effort") }, false},
		{"nullable retained", func(session map[string]any) { session["effort"] = nil }, true},
		{"nested required omitted", func(session map[string]any) {
			delete(session["kernel"].(map[string]any), "live_job_count")
		}, false},
		{"nested nullable retained", func(session map[string]any) {
			session["kernel"].(map[string]any)["live_job_count"] = nil
		}, true},
		{"job list omitted", func(session map[string]any) {
			delete(session["kernel"].(map[string]any), "running_jobs")
		}, false},
		{"unknown job list", func(session map[string]any) {
			session["kernel"].(map[string]any)["running_jobs"] = nil
		}, true},
		{"job pid omitted", func(session map[string]any) {
			session["kernel"].(map[string]any)["running_jobs"] = []any{map[string]any{"id": "j", "command": "sleep 10"}}
		}, false},
		{"nullable job pid", func(session map[string]any) {
			session["kernel"].(map[string]any)["running_jobs"] = []any{map[string]any{"id": "j", "pid": nil, "command": "sleep 10", "kind": "command", "parent_id": nil, "started_at": 0}}
		}, true},
		{"job started_at omitted", func(session map[string]any) {
			session["kernel"].(map[string]any)["running_jobs"] = []any{map[string]any{"id": "j", "pid": nil, "command": "sleep 10"}}
		}, false},
		{"null scalar", func(session map[string]any) {
			session["status"].(map[string]any)["interrupt_requested"] = nil
		}, false},
		{"null array", func(session map[string]any) { session["glances"] = nil }, false},
		{"null object", func(session map[string]any) { session["preferences"] = nil }, false},
		{"optional progress preview omitted", func(session map[string]any) {
			progress := canonicalProgress("call")
			delete(progress, "preview")
			session["current_progress"] = []any{progress}
		}, true},
		{"optional progress preview null", func(session map[string]any) {
			progress := canonicalProgress("call")
			progress["preview"] = nil
			session["current_progress"] = []any{progress}
		}, false},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			session := canonicalSession("s", generationA, 0)
			scenario.change(session)
			conn := uncheckedConnection(t, func(w http.ResponseWriter, request *http.Request) {
				if request.URL.RequestURI() != "/sessions/s?tail=0" {
					t.Errorf("unexpected session read %s", request.URL)
				}
				_ = json.NewEncoder(w).Encode(session)
			})
			captured, err := GetSession(t.Context(), conn, "s")
			if scenario.valid {
				if err != nil || captured.ID != "s" {
					t.Fatalf("nullable native fact rejected: %+v, %v", captured, err)
				}
			} else if _, ok := errors.AsType[*ProtocolError](err); !ok {
				t.Fatalf("malformed required member accepted: %v", err)
			}
		})
	}
}

func TestSessionRejectsMissingNestedMembers(t *testing.T) {
	for _, valid := range []bool{true, false} {
		session := canonicalSession("s", generationA, 0)
		if !valid {
			delete(session["kernel"].(map[string]any), "live_job_count")
		}
		payload, err := json.Marshal(session)
		if err != nil {
			t.Fatal(err)
		}
		var decoded protocol.Session
		err = decodeRequired(payload, &decoded)
		if (err == nil) != valid {
			t.Fatalf("nested session validation valid=%v: %v", valid, err)
		}
	}
}

func TestModelPagingRejectsRepeatedTokens(t *testing.T) {
	calls := 0
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		calls++
		if calls == 1 && r.URL.Query().Get("next") != "" || calls == 2 && r.URL.Query().Get("next") != "same" {
			t.Errorf("wrong cursor at page %d: %s", calls, r.URL)
		}
		_, _ = fmt.Fprint(w, `{"items":[],"next":"same"}`)
	})
	if _, err := ListModels(t.Context(), conn, "provider", ""); err == nil || calls != 2 {
		t.Fatalf("repeated cursor accepted: calls=%d, error=%v", calls, err)
	}
}

// The window a frame declares is what the client's decoder holds for as long
// as the body is open, and a session stream keeps one open for the client's
// life. The daemon compresses with a 64 KiB window; a daemon that predates it
// declares level 1's 512 KiB one, and both must decode.
func TestCodedResponseWindows(t *testing.T) {
	payload := []byte(strings.Repeat("the client keeps one decoder for its session stream. ", 22000))
	for _, window := range []uint32{64 << 10, 512 << 10} {
		encoder, err := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedFastest), zstd.WithEncoderConcurrency(1), zstd.WithWindowSize(int(window)))
		if err != nil {
			t.Fatal(err)
		}
		encoded := encoder.EncodeAll(payload, nil)
		_ = encoder.Close()
		var header zstd.Header
		if decodeErr := header.Decode(encoded); decodeErr != nil {
			t.Fatal(decodeErr)
		}
		if header.WindowSize != uint64(window) {
			t.Fatalf("frame declares window %d, want %d", header.WindowSize, window)
		}
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Encoding", "zstd")
			_, _ = w.Write(encoded)
		}))
		client := &http.Client{Transport: codingTransport{base: http.DefaultTransport}}
		req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, server.URL, http.NoBody)
		if err != nil {
			t.Fatal(err)
		}
		response, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		got, err := io.ReadAll(response.Body)
		_ = response.Body.Close()
		server.Close()
		if err != nil || !bytes.Equal(got, payload) {
			t.Fatalf("window %d: decoded %d of %d bytes: %v", window, len(got), len(payload), err)
		}
	}
}

// A fresh decoder allocates the frame header's tables and window for every
// response; the pooled one reuses them, which is what this measures.
func BenchmarkZstdResponse(b *testing.B) {
	payload := []byte(`{"items":[` + strings.Repeat(`{"id":"0123456789abcdef","kind":"assistant","text":"`+strings.Repeat("durable history content ", 200)+`"},`, 16) + `{}]}`)
	encoder, err := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedFastest), zstd.WithEncoderConcurrency(1))
	if err != nil {
		b.Fatal(err)
	}
	encoded := encoder.EncodeAll(payload, nil)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Encoding", "zstd")
		_, _ = w.Write(encoded)
	}))
	defer server.Close()
	client := &http.Client{Transport: codingTransport{base: http.DefaultTransport}}
	b.SetBytes(int64(len(payload)))
	b.ReportAllocs()
	for b.Loop() {
		req, err := http.NewRequestWithContext(b.Context(), http.MethodGet, server.URL, http.NoBody)
		if err != nil {
			b.Fatal(err)
		}
		response, err := client.Do(req)
		if err != nil {
			b.Fatal(err)
		}
		n, err := io.Copy(io.Discard, response.Body)
		_ = response.Body.Close()
		if err != nil || n != int64(len(payload)) {
			b.Fatalf("decoded %d of %d bytes: %v", n, len(payload), err)
		}
	}
}

// A large request body crosses zstd-coded only to a daemon that advertises
// zstd_requests, and decodes to the request it would have sent uncoded; a
// small one, or one to a daemon without the capability, crosses as identity.
func TestLargeRequestBodiesAreCodedOnlyWhenAdvertised(t *testing.T) {
	type seen struct {
		coding string
		text   string
	}
	for _, advertised := range []bool{false, true} {
		var mu sync.Mutex
		var last seen
		server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/server" {
				var resource map[string]any
				_ = json.Unmarshal([]byte(testwire.Server), &resource)
				if advertised {
					resource["capabilities"].(map[string]any)["zstd_requests"] = 1
				}
				_ = json.NewEncoder(w).Encode(resource)
				return
			}
			var body io.Reader = r.Body
			coding := r.Header.Get("Content-Encoding")
			if coding == "zstd" {
				decoder, err := zstd.NewReader(r.Body)
				if err != nil {
					t.Error(err)
					return
				}
				defer decoder.Close()
				body = decoder
			}
			var request struct {
				Text string `json:"text"`
			}
			if err := json.NewDecoder(body).Decode(&request); err != nil {
				t.Errorf("request body: %v", err)
			}
			mu.Lock()
			last = seen{coding: coding, text: request.Text}
			mu.Unlock()
			id := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(canonicalInput("s", id, "message", "pending"))
		}))
		conn := attachFake(t, server)
		property.Check(t, func(r *rapid.T) {
			large := rapid.Bool().Draw(r, "large")
			size := rapid.IntRange(1, 8<<10).Draw(r, "small size")
			if large {
				size = rapid.IntRange(24<<10, 64<<10).Draw(r, "large size")
			}
			unit := rapid.SampledFrom([]string{"a", "é", "line\n", "\"quoted\" "}).Draw(r, "unit")
			prompt := strings.Repeat(unit, size/len(unit)+1)
			if _, err := Submit(t.Context(), conn, "s", SubmissionRequest{Content: &prompt}); err != nil {
				r.Fatal(err)
			}
			mu.Lock()
			defer mu.Unlock()
			if want := large && advertised; (last.coding == "zstd") != want || (!want && last.coding != "") {
				r.Fatalf("advertised=%v large=%v crossed as %q", advertised, large, last.coding)
			}
			if last.text != prompt {
				r.Fatal("the coded body did not decode to the prompt")
			}
		})
	}
}

// Error decoding must preserve status and structured causes even for malformed
// responses, which the real daemon E2E suite does not produce.

func TestHTTPFailuresRetainIdentity(t *testing.T) {
	for _, tc := range []struct {
		name, body, code string
		status           int
	}{
		{"workspace", `{"type":"about:blank","title":"Workspace unavailable","status":503,"code":"workspace_unavailable","detail":"wording can change"}`, "workspace_unavailable", 503},
		{"forbidden", `{"type":"about:blank","title":"Forbidden","status":403,"code":"forbidden","detail":"access denied"}`, "forbidden", 403},
		{"unauthorized", `{"type":"about:blank","title":"Unauthorized","status":401,"code":"unauthorized","detail":"sign in again"}`, "unauthorized", 401},
		{"code only", `{"code":"busy"}`, "busy", 503},
		{"malformed", `<html>bad gateway</html>`, "", 502},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			}))
			defer server.Close()
			// This fixed peer has no discovery directory; authentication errors stay local.
			conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port}, nil)
			_, requestErr := conn.binding().requestBytes(context.Background(), &operation{Name: "read failure", Method: http.MethodGet, Path: "/failure", Policy: readRecovery})
			client := NewChatClient(conn, "session")
			_, _, chatErr := client.GetSessionStatus(context.Background())
			for _, err := range []error{requestErr, chatErr} {
				err = fmt.Errorf("request context: %w", err)
				var apiErr *APIError
				if !errors.As(err, &apiErr) || apiErr.StatusCode != tc.status || apiErr.Code != tc.code {
					t.Fatalf("lost HTTP failure identity: %v", err)
				}
				if strings.Contains(err.Error(), "<html>") {
					t.Fatalf("exposed unstructured response body: %v", err)
				}
			}
		})
	}
}

// Connection snapshot races, refresh wait cancellation, and pooled transport
// retries need deterministic gates that a live daemon cannot reliably expose.

type captureTransport struct {
	entered chan *http.Request
	release chan struct{}
	body    string
	status  int
}

func (transport captureTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	transport.entered <- request
	<-transport.release
	body, status := transport.body, transport.status
	if body == "" {
		body = `{"result":"accepted"}`
	}
	if status == 0 {
		status = http.StatusOK
	}
	return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(body)), Header: make(http.Header)}, nil
}

func TestOperationUsesCapturedAddressAndToken(t *testing.T) {
	conn := NewConnection(ConnectionSnapshot{Port: 34567, Token: "old"}, nil)
	transport := captureTransport{entered: make(chan *http.Request), release: make(chan struct{})}
	conn.HTTPClient().Transport = transport
	finished := make(chan error, 1)
	go func() {
		_, err := conn.binding().requestBytes(context.Background(), &operation{Name: "submit", Method: http.MethodPost, Path: "/sessions/s/inputs/i", Body: map[string]string{"text": "hello"}, Policy: authRecovery})
		finished <- err
	}()
	request := <-transport.entered
	conn.Update(NewConnection(ConnectionSnapshot{Port: 45678, Token: "new"}, nil))
	if request.URL.Host != "127.0.0.1:34567" || request.Header.Get("Authorization") != "Bearer old" {
		t.Errorf("request mixed connection snapshots: %s, %s", request.URL.Host, request.Header.Get("Authorization"))
	}
	close(transport.release)
	if err := <-finished; err != nil {
		t.Fatal(err)
	}
}

func TestPooledMutationAcknowledgementLossIsNotReplayed(t *testing.T) {
	for _, test := range []struct {
		body   any
		name   string
		method string
	}{
		{name: "submission", method: http.MethodPost, body: map[string]string{"text": "hello"}},
		{name: "sign-in start", method: http.MethodPost},
		{name: "delete", method: http.MethodDelete},
	} {
		t.Run(test.name, func(t *testing.T) {
			var calls atomic.Int32
			var connections atomic.Int32
			server := httptest.NewUnstartedServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
				_, _ = io.Copy(io.Discard, request.Body)
				if calls.Add(1) == 1 {
					_, _ = writer.Write([]byte(`{"result":"accepted"}`))
					return
				}
				connection, _, err := writer.(http.Hijacker).Hijack()
				if err != nil {
					t.Error(err)
					return
				}
				_ = connection.Close()
			}))
			server.Config.ConnState = func(_ net.Conn, state http.ConnState) {
				if state == http.StateNew {
					connections.Add(1)
				}
			}
			server.Start()
			defer server.Close()
			conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port}, nil)
			defer conn.HTTPClient().CloseIdleConnections()
			op := operation{Name: "submit", Method: test.method, Path: "/sessions/s/inputs/i", Body: test.body, Policy: authRecovery}
			if _, err := conn.binding().requestBytes(context.Background(), &op); err != nil {
				t.Fatal(err)
			}
			_, err := conn.binding().requestBytes(context.Background(), &op)
			if _, ok := errors.AsType[*UncertainOutcomeError](err); !ok {
				t.Fatalf("lost response returned %v", err)
			}
			if calls.Load() != 2 || connections.Load() != 1 {
				t.Fatalf("mutation was replayed or fixture missed reuse: calls=%d connections=%d", calls.Load(), connections.Load())
			}
		})
	}
}

func TestConcurrentOperationsNeverMixConnectionSnapshots(t *testing.T) {
	var failures atomic.Int32
	newServer := func(token string) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
			if request.Header.Get("Authorization") != "Bearer "+token {
				failures.Add(1)
			}
			_, _ = writer.Write([]byte(`{}`))
		}))
	}
	first, second := newServer("first"), newServer("second")
	defer first.Close()
	defer second.Close()
	firstConn := NewConnection(ConnectionSnapshot{Port: first.Listener.Addr().(*net.TCPAddr).Port, Token: "first"}, nil)
	secondConn := NewConnection(ConnectionSnapshot{Port: second.Listener.Addr().(*net.TCPAddr).Port, Token: "second"}, nil)
	conn := NewConnection(firstConn.Snapshot(), nil)
	defer conn.HTTPClient().CloseIdleConnections()
	var readers sync.WaitGroup
	for range 4 {
		readers.Go(func() {
			for range 50 {
				_, err := conn.binding().requestBytes(context.Background(), &operation{Name: "read", Method: http.MethodGet, Path: "/server", Policy: readRecovery})
				if err != nil {
					t.Error(err)
				}
			}
		})
	}
	for range 100 {
		conn.Update(secondConn)
		conn.Update(firstConn)
	}
	readers.Wait()
	if failures.Load() != 0 {
		t.Fatalf("%d requests paired address with another daemon's token", failures.Load())
	}
}

// Auth refusal must prove non-admission before a mutation can be dispatched again.
func TestMutationAuthRecoveryBudget(t *testing.T) {
	for _, test := range []struct {
		name       string
		token      string
		status     int
		expected   int32
		marker     bool
		rediscover bool
		repeated   bool
	}{
		{name: "changed credentials", marker: true, status: 401, token: "new", rediscover: true, expected: 2},
		{name: "unchanged credentials", marker: true, status: 401, token: "old", rediscover: true, expected: 1},
		{name: "unmarked refusal", status: 403, token: "new", rediscover: true, expected: 1},
		{name: "unmarked unauthorized", status: 401, token: "new", rediscover: true, expected: 1},
		{name: "marked unauthorized", marker: true, status: 401, token: "new", rediscover: true, expected: 2},
		{name: "no discovery", marker: true, status: 401, token: "new", expected: 1},
		{name: "repeated refusal", marker: true, status: 401, token: "new", rediscover: true, repeated: true, expected: 2},
	} {
		t.Run(test.name, func(t *testing.T) {
			var calls atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
				if request.URL.Path == "/server" {
					_, _ = writer.Write([]byte(readyServer))
					return
				}
				count := calls.Add(1)
				if count == 1 || test.repeated {
					writer.WriteHeader(test.status)
					if test.marker {
						_, _ = writer.Write([]byte(`{"type":"about:blank","title":"Unauthorized","status":401,"code":"authentication_required","detail":"invalid bearer"}`))
					} else {
						_, _ = writer.Write([]byte(`{"detail":"forbidden"}`))
					}
					return
				}
				if request.Header.Get("Authorization") != "Bearer new" {
					t.Errorf("recovery reused old credentials")
				}
				_, _ = writer.Write([]byte(`{"result":"accepted"}`))
			}))
			defer server.Close()
			port := server.Listener.Addr().(*net.TCPAddr).Port
			var rediscover Rediscovery
			if test.rediscover {
				rediscover = func(context.Context) (ConnectionSnapshot, error) {
					return ConnectionSnapshot{Port: port, Token: test.token, Version: ProtocolVersion}, nil
				}
			}
			conn := NewConnection(ConnectionSnapshot{Port: port, Token: "old", Version: ProtocolVersion}, rediscover)
			defer conn.HTTPClient().CloseIdleConnections()
			_, err := conn.binding().requestBytes(context.Background(), &operation{Name: "mutate", Method: http.MethodPost, Path: "/sessions/s/inputs/i", Policy: authRecovery})
			if calls.Load() != test.expected {
				t.Fatalf("got %d dispatches, expected %d", calls.Load(), test.expected)
			}
			success := test.expected == 2 && !test.repeated
			if (err == nil) != success {
				t.Fatalf("unexpected result %v", err)
			}
			if !success {
				if _, uncertain := errors.AsType[*UncertainOutcomeError](err); uncertain {
					t.Fatalf("pre-admission rejection reported uncertain: %v", err)
				}
			}
		})
	}
}

func TestReadRecoveryIncludesTruncatedBody(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.URL.Path == "/server" {
			_, _ = writer.Write([]byte(readyServer))
			return
		}
		if calls.Add(1) == 1 {
			writer.Header().Set("Content-Length", "100")
			_, _ = writer.Write([]byte(`{"ok":`))
			return
		}
		_, _ = writer.Write([]byte(`{"items":[],"next":null}`))
	}))
	defer server.Close()
	snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}
	conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return snapshot, nil })
	defer conn.HTTPClient().CloseIdleConnections()
	result, err := ListSessions(context.Background(), conn)
	if err != nil || len(result) != 0 || calls.Load() != 2 {
		t.Fatalf("truncated read did not recover once: %v, %v, %d", result, err, calls.Load())
	}
}

func TestMalformedMutationAcknowledgementIsUncertain(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) { calls.Add(1); _, _ = writer.Write([]byte(`{"ok":`)) }))
	defer server.Close()
	conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port}, nil)
	defer conn.HTTPClient().CloseIdleConnections()
	_, err := requestJSON[protocol.Interruption](context.Background(), conn, operation{Name: "interrupt session", Method: http.MethodPost, Path: "/sessions/s/interrupt", Body: struct{}{}, Policy: noRecovery})
	if _, ok := errors.AsType[*UncertainOutcomeError](err); !ok {
		t.Fatalf("invalid acknowledgement returned %v", err)
	}
	if !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("decode cause lost: %v", err)
	}
	if calls.Load() != 1 {
		t.Fatalf("invalid acknowledgement replayed %d times", calls.Load())
	}
}

func TestRecordOpenDoesNotRecoverAuthentication(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.URL.Path == "/server" {
			_, _ = writer.Write([]byte(readyServer))
			return
		}
		calls.Add(1)
		writer.WriteHeader(http.StatusUnauthorized)
		_, _ = writer.Write([]byte(`{"type":"about:blank","title":"Unauthorized","status":401,"code":"authentication_required","detail":"invalid bearer"}`))
	}))
	defer server.Close()
	snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "new", Version: ProtocolVersion}
	replacement := snapshot
	snapshot.Token = "old"
	conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return replacement, nil })
	defer conn.HTTPClient().CloseIdleConnections()
	_, err := RecordOpen(context.Background(), conn, "test")
	if err == nil || calls.Load() != 1 || conn.Snapshot().Token != "old" {
		t.Fatalf("open recovered authentication: %v, %d, %s", err, calls.Load(), conn.Snapshot().Token)
	}
}

type trackedResponseBody struct {
	io.Reader

	closed bool
}

func (body *trackedResponseBody) Close() error { body.closed = true; return nil }

type responseTransport struct{ response *http.Response }

func (transport responseTransport) RoundTrip(_ *http.Request) (*http.Response, error) {
	return transport.response, nil
}

func TestOperationClosesResponsesAndBoundsReads(t *testing.T) {
	for _, test := range []struct {
		name    string
		content string
		status  int
		success bool
	}{
		{name: "success", status: 200, content: "ok", success: true},
		{name: "oversized success", status: 200, content: strings.Repeat("x", responseBytes+1)},
		{name: "rejection", status: 403, content: strings.Repeat("x", errorResponseBytes+1)},
		{name: "server failure", status: 503, content: "bad"},
	} {
		t.Run(test.name, func(t *testing.T) {
			body := &trackedResponseBody{Reader: strings.NewReader(test.content)}
			conn := NewConnection(ConnectionSnapshot{Port: 12345}, nil)
			conn.HTTPClient().Transport = responseTransport{response: &http.Response{StatusCode: test.status, Body: body, Header: make(http.Header)}}
			_, err := conn.binding().requestBytes(context.Background(), &operation{Name: "mutate", Method: http.MethodPost, Path: "/sessions/s/inputs/i", Policy: authRecovery})
			if !body.closed {
				t.Fatal("operation leaked response body")
			}
			if (err == nil) != test.success {
				t.Fatalf("unexpected result %v", err)
			}
			if test.name == "oversized success" {
				if _, uncertain := errors.AsType[*UncertainOutcomeError](err); !uncertain {
					t.Fatalf("lost acknowledgement not uncertain: %v", err)
				}
			}
		})
	}
}

func TestMutationRedirectIsNotFollowed(t *testing.T) {
	var admissions atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		admissions.Add(1)
		_, _ = writer.Write([]byte(`{}`))
	}))
	defer target.Close()
	source := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		http.Redirect(writer, request, target.URL, http.StatusTemporaryRedirect)
	}))
	defer source.Close()
	conn := NewConnection(ConnectionSnapshot{Port: source.Listener.Addr().(*net.TCPAddr).Port}, nil)
	defer conn.HTTPClient().CloseIdleConnections()
	_, err := conn.binding().requestBytes(context.Background(), &operation{Name: "mutate", Method: http.MethodPost, Path: "/sessions/s/inputs/i", Body: map[string]string{"text": "hello"}, Policy: authRecovery})
	failure, ok := errors.AsType[*APIError](err)
	if !ok || failure.StatusCode != http.StatusTemporaryRedirect || admissions.Load() != 0 {
		t.Fatalf("redirect policy changed: %v admissions=%d", err, admissions.Load())
	}
}

// A declared mutation with no body bindings still sends the empty object its
// operation requires: /retitle reached the daemon with no body and was
// refused. The fake checks the request against the contract.
func TestDeclaredMutationWithoutBindingsSendsAnEmptyObject(t *testing.T) {
	var body []byte
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ = io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"message":"Generating a session name."}`)
	})
	action := PageAction{Operation: protocol.ActionOperation{Method: http.MethodPost, PathTemplate: "/sessions/owner/title-generation", ResultSchema: json.RawMessage(`{}`)}}
	if _, err := ExecutePageAction(t.Context(), conn, PageActionRequest{Action: action, Session: &Session{ID: "owner"}}); err != nil {
		t.Fatal(err)
	}
	if string(body) != "{}" {
		t.Fatalf("sent body %q", body)
	}
}

const (
	generationA = testwire.GenerationA
	generationB = testwire.GenerationB
)

var (
	canonicalSession  = testwire.Session
	canonicalConfig   = testwire.Configuration
	canonicalInput    = testwire.Input
	canonicalEvent    = testwire.Event
	canonicalText     = testwire.Text
	canonicalProgress = testwire.Progress
)

// controlledConnection attaches to a fake daemon whose exchanges are checked
// against docs/openapi.yaml, so its fixtures cannot drift from the contract.
func controlledConnection(t *testing.T, handler http.HandlerFunc) *Connection {
	t.Helper()
	return attachFake(t, testwire.NewDaemon(t, serverResource(handler)))
}

// controlledEventsConnection attaches to a checked fake daemon that serves
// both HTTP routes and native WebSocket follows on GET /events.
func controlledEventsConnection(t *testing.T, handler http.HandlerFunc, follow testwire.FollowHandler) *Connection {
	t.Helper()
	if handler == nil {
		handler = http.NotFound
	}
	return attachFake(t, testwire.NewDaemonWithEvents(t, serverResource(handler), follow))
}

// uncheckedConnection attaches to a fake that answers what no daemon sends on
// purpose: a broken batch, an unknown event or state, or an extension route the
// contract leaves to its declaration.
func uncheckedConnection(t *testing.T, handler http.HandlerFunc) *Connection {
	t.Helper()
	server := httptest.NewServer(testwire.Events(serverResource(handler), nil))
	t.Cleanup(server.Close)
	return attachFake(t, server)
}

// uncheckedEventsConnection attaches to an unchecked fake serving native
// WebSocket follows on GET /events.
func uncheckedEventsConnection(t *testing.T, follow testwire.FollowHandler) *Connection {
	t.Helper()
	server := httptest.NewServer(testwire.Events(serverResource(http.NotFound), follow))
	t.Cleanup(server.Close)
	return attachFake(t, server)
}

func serverResource(handler http.HandlerFunc) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		handler(w, r)
	})
}

func attachFake(t *testing.T, server *httptest.Server) *Connection {
	t.Helper()
	conn, err := Attach(t.Context(), ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	return conn
}
