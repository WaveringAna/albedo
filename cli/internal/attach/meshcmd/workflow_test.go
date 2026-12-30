package meshcmd_test

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/cli"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/mesh"
	"albedo/cli/internal/testutil/testwire"
)

const session = "019c1234-5678-7000-8000-000000000001"

func localCLI(t *testing.T, handler http.HandlerFunc) func(...string) (string, error) {
	t.Helper()
	server := testwire.NewDaemon(t, handler)
	deps := meshDependencies()
	port := server.Listener.Addr().(*net.TCPAddr).Port
	deps.Application.Connect = func(context.Context) (*daemon.Connection, error) {
		return daemon.NewConnection(daemon.ConnectionSnapshot{Port: port, Token: "local"}, nil), nil
	}
	return func(args ...string) (string, error) {
		var out strings.Builder
		err := cli.Execute(t.Context(), args, deps, cli.Streams{Out: &out, Err: io.Discard})
		return out.String(), err
	}
}

func TestOfflineReadOnly(t *testing.T) {
	testwire.MeshControl(t, func(req mesh.Request, conn net.Conn) {
		if req.Op == "machines" {
			_, _ = fmt.Fprintf(conn, `{"ok":true,"peers":[{"id":%q,"name":"box"}]}`+"\n", testwire.PeerID)
			return
		}
		_, _ = io.WriteString(conn, "{\"ok\":false,\"error\":\"offline\"}\n")
	})
	const path = "/server/mesh/replicas"
	text := []byte("reply")
	ref := fmt.Sprintf("%x", sha256.Sum256(text))
	blob := fmt.Appendf(nil, `[{"id":"a","kind":"assistant","position":3,"content":[{"kind":"reference","reference":{"field":"text","bytes":5},"blob":%q}]}]`, ref)
	digest := fmt.Sprintf("%x", sha256.Sum256(blob))
	run := localCLI(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		saved := protocol.MeshReplica{Session: session, Owner: testwire.PeerID, ReadOnly: true, Name: "saved", SyncedAt: 100, HighWater: 3, Count: new(int64(3))}
		if r.URL.Path == path {
			other := saved
			other.Owner, other.Name = strings.Repeat("1", 64), "wrong"
			_ = json.NewEncoder(w).Encode(protocol.MeshReplicas{Replicas: []protocol.MeshReplica{other, saved}, Offers: []protocol.MeshReplicaOffer{}, Failed: []string{}})
			return
		}
		if r.URL.Path != path+"/"+testwire.PeerID+"/"+session {
			t.Errorf("unexpected local request %s", r.URL)
			return
		}
		page := struct {
			protocol.MeshReplica

			Next  *int            `json:"next"`
			Items json.RawMessage `json:"items,omitempty"`
			Data  []byte          `json:"data,omitempty"`
		}{MeshReplica: saved}
		switch r.URL.Query().Get("blob") + ":" + r.URL.Query().Get("offset") {
		case ":0":
			page.Items = []byte(`[{"id":"old","position":1,"kind":"user","content":[{"kind":"text","text":"older"}]},{"id":"u","position":2,"kind":"user","content":[{"kind":"text","text":"newer"}]}]`)
			page.Next = new(2)
		case ":2":
			page.Items = fmt.Appendf(nil, `[{"id":"a","kind":"assistant","page_blob":%q,"index":0}]`, digest)
		case digest + ":0":
			page.Data = blob
		case ref + ":0":
			page.Data, page.Next = text[:2], new(2)
		case ref + ":2":
			page.Data = text[2:]
		default:
			t.Errorf("unexpected offset %s", r.URL)
		}
		_ = json.NewEncoder(w).Encode(page)
	})
	out, err := run("--on", "box", "sessions", "--json")
	if err != nil || !strings.Contains(out, `"read_only": true`) || strings.Contains(out, "wrong") {
		t.Fatalf("list %q %v", out, err)
	}
	out, err = run("--on", "box", "sessions", "read", session[:8])
	if err != nil || !strings.Contains(out, "newer\n[assistant] reply") || strings.Contains(out, "older") {
		t.Fatalf("read %q %v", out, err)
	}
	if _, err = run("sessions", "--on", "box", "send", session, "unsent"); err == nil {
		t.Fatal("sent while offline")
	}
}

func TestOnlineRefusalNeverReadsCopy(t *testing.T) {
	peer := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = io.WriteString(w, testwire.Server)
			return
		}
		testwire.WriteProblem(w, http.StatusForbidden, "forbidden", "not permitted")
	}))
	testwire.MeshPeer(t, peer.Listener.Addr().String())
	run := localCLI(t, func(_ http.ResponseWriter, r *http.Request) { t.Errorf("local request after refusal: %s", r.URL) })
	if _, err := run("sessions", "--on", "box"); err == nil {
		t.Fatal("ignored refusal")
	}
}

func TestReplicationRequiresExplicitStop(t *testing.T) {
	var writes [][]string
	run := localCLI(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPut || r.URL.Path != "/server/mesh/replication/"+session {
			t.Errorf("unexpected request %s", r.URL)
		}
		var req protocol.MeshReplicationRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			t.Error(err)
		}
		writes = append(writes, req.Peers)
		peers := []string{}
		if len(req.Peers) > 0 {
			peers = append(peers, testwire.PeerID)
		}
		_ = json.NewEncoder(w).Encode(protocol.MeshReplication{Session: session, Owner: strings.Repeat("0", 64), Peers: peers})
	})
	if _, err := run("replicate", session, "box"); err != nil {
		t.Fatal(err)
	}
	if _, err := run("replicate", session); err == nil {
		t.Fatal("accepted an empty replacement")
	}
	if _, err := run("replicate", session, "--stop"); err != nil {
		t.Fatal(err)
	}
	if len(writes) != 2 || !slices.Equal(writes[0], []string{"box"}) || len(writes[1]) != 0 {
		t.Fatalf("writes: %v", writes)
	}
}

func TestStandbysStayPairedWithTheirWorkspaces(t *testing.T) {
	type enable struct {
		Op      string            `json:"op"`
		Session string            `json:"session"`
		Targets map[string]string `json:"targets"`
	}
	testwire.MeshControl(t, func(req enable, conn net.Conn) {
		if req.Op != "failover-enable" || req.Session != session {
			t.Errorf("wrong operation %+v", req)
		}
		if req.Targets["desk"] != "/project:1" || req.Targets["box"] != "/project,2" {
			t.Errorf("standbys: %v", req.Targets)
		}
		_, _ = io.WriteString(conn, `{"ok":true}`+"\n")
	})
	args := []string{"failover", session, "--standby", "desk:/project:1", "--standby", "box:/project,2"}
	if err := cli.Execute(t.Context(), args, meshDependencies(), cli.Streams{Out: io.Discard, Err: io.Discard}); err != nil {
		t.Fatal(err)
	}
}

func TestReconcileOnlySendsConfirmedRevision(t *testing.T) {
	type acknowledgment struct {
		Op           string `json:"op"`
		Session      string `json:"session"`
		Revision     uint64 `json:"revision"`
		Acknowledged bool   `json:"acknowledged"`
	}
	testwire.MeshControl(t, func(req acknowledgment, conn net.Conn) {
		if req != (acknowledgment{"failover-reconcile", session, 19, true}) {
			t.Errorf("unexpected acknowledgment: %+v", req)
		}
		_, _ = io.WriteString(conn, `{"ok":true}`+"\n")
	})
	execute := func(flags ...string) error {
		args := append([]string{"failover", "reconcile", session}, flags...)
		return cli.Execute(t.Context(), args, meshDependencies(), cli.Streams{Out: io.Discard, Err: io.Discard})
	}
	for _, flags := range [][]string{{"--confirm-effects"}, {"--revision", "19"}, {"--revision", "19", "--confirm-effects=false"}, {"--revision", "-1", "--confirm-effects"}} {
		if err := execute(flags...); err == nil {
			t.Errorf("accepted %v", flags)
		}
	}
	if err := execute("--revision", "19", "--confirm-effects"); err != nil {
		t.Fatal(err)
	}
}

func TestPreparedMoveRequiresProfileChoice(t *testing.T) {
	const target = "iroh://" + testwire.PeerID + "/ready"
	run := localCLI(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/transfers/preflight":
			fit := protocol.TransferRunsThere{SessionID: session, Profile: "old", Name: "worker", Model: "model", Reason: new("missing profile"), Alternatives: []string{"new"}}
			_ = json.NewEncoder(w).Encode(protocol.TransferPreflight{Available: true, Sessions: []string{session}, RunsThere: []protocol.TransferRunsThere{fit}, TargetDaemon: protocol.TransferTargetDaemon{Host: "box"}})
		case "/sessions/" + session + "/move":
			var req protocol.MoveSessionToDaemonJSONBody
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Profiles[session] != "new" {
				t.Errorf("profile choice %+v: %v", req, err)
			}
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(protocol.Move{ID: req.TransferID, SessionID: session, Target: req.Target, State: "checking", Lost: []string{}, Bindings: []protocol.MoveBinding{}})
		default:
			t.Errorf("unexpected request to %s", r.URL)
		}
	})
	if _, err := run("handoff", "move", session, target); err == nil {
		t.Fatal("chose a new profile without asking")
	}
	if _, err := run("handoff", "move", session, target, "--profile", session+"=new"); err != nil {
		t.Fatal(err)
	}
}

func TestApprovedHandoffUsesPreparedIdentity(t *testing.T) {
	const target = "iroh://" + testwire.PeerID + "/new"
	status := protocol.MeshGitStatus{Head: strings.Repeat("a", 40), Cwd: "/src", Dirty: []string{"file,1"}, Untracked: []string{"excluded"}, Kept: []string{}, Unpushed: 1, Remote: "origin", StatusID: "review"}
	var ops []string
	run := localCLI(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		write := json.NewEncoder(w).Encode
		switch r.URL.Path {
		case "/server/mesh/handoff":
			var req protocol.MeshGitHandoffRequest
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				t.Error(err)
			}
			ops = append(ops, req.Op)
			if req.Op == "git-status" {
				_ = write(status)
				return
			}
			if !req.Consent || req.Head != status.Head || req.StatusID != status.StatusID || !slices.Equal(req.Paths, []string{"file,1"}) {
				t.Errorf("approval mismatch: %+v", req)
			}
			_ = write(protocol.MeshGitHandoff{Branch: req.Branch, Commit: strings.Repeat("b", 40), Remote: "origin", Target: testwire.PeerID, Cwd: req.Cwd})
		case "/transfers/preflight":
			ops = append(ops, "preflight")
			if r.URL.Query().Get("target") != target {
				t.Errorf("preflight %s", r.URL)
			}
			_ = write(protocol.TransferPreflight{Available: true, Sessions: []string{session}, RunsThere: []protocol.TransferRunsThere{}, TargetDaemon: protocol.TransferTargetDaemon{Host: "box"}})
		case "/sessions/" + session + "/move":
			ops = append(ops, "move")
			var req protocol.MoveSessionToDaemonJSONBody
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Target != target {
				t.Errorf("move %+v: %v", req, err)
			}
			w.WriteHeader(http.StatusAccepted)
			_ = write(protocol.Move{ID: req.TransferID, SessionID: session, Target: req.Target, State: "checklist", Lost: []string{}, Bindings: []protocol.MoveBinding{}})
		default:
			t.Errorf("unexpected request: %s", r.URL)
		}
	})
	args := []string{"handoff", session, "--to", "box", "--repo", "/repo", "--cwd", "/new", "--branch", "albedo/new", "--path", "file,1", "--json"}
	if _, err := run(args...); err != nil {
		t.Fatal(err)
	}
	if _, err := run(append(args, "--push", "stale")...); err == nil {
		t.Fatal("pushed a stale preview")
	}
	out, err := run(append(args, "--push", "review")...)
	if err != nil || !strings.Contains(out, `"state":"checklist"`) {
		t.Fatalf("got %q %v", out, err)
	}
	if strings.Join(ops, ",") != "git-status,git-status,git-status,git-handoff,preflight,move" {
		t.Fatalf("unexpected push or finish: %v", ops)
	}
}

// This computer's folder means nothing on another machine, so opening one
// that has no sessions yet must not start a session there.
func TestOpeningAMachineCreatesNothingThere(t *testing.T) {
	peer := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method != http.MethodGet:
			t.Errorf("wrote to the machine: %s %s", r.Method, r.URL)
			testwire.WriteProblem(w, http.StatusForbidden, "forbidden", "not permitted")
		case r.URL.Path == "/server":
			_, _ = io.WriteString(w, testwire.Server)
		case r.URL.Path == "/settings":
			settings := testwire.Settings()
			settings["providers"].(map[string]any)["default_profile"] = "fixture"
			_ = json.NewEncoder(w).Encode(settings)
		default:
			_, _ = io.WriteString(w, `{"items":[],"next":null}`)
		}
	}))
	testwire.MeshPeer(t, peer.Listener.Addr().String())
	deps := meshDependencies()
	local := testwire.NewDaemon(t, http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) { t.Errorf("asked this computer: %s", r.URL) }))
	port := local.Listener.Addr().(*net.TCPAddr).Port
	deps.Application.Connect = func(context.Context) (*daemon.Connection, error) {
		return daemon.NewConnection(daemon.ConnectionSnapshot{Port: port, Token: "local"}, nil), nil
	}
	var out strings.Builder
	if err := cli.ExecuteComponent(t.Context(), cli.TUIRoot, []string{"--on", "box"}, deps, cli.Streams{Out: &out, Err: io.Discard}); err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(out.String()) != `{"sessions":[]}` {
		t.Fatalf("opened %q", out.String())
	}
}
