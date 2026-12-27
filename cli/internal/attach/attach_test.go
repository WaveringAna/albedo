// The attach drives ssh, which no daemon e2e test can stand in for: these
// pin the argv it runs (token never on it), the teardown, and the deadline
// on a host that never answers.
package attach

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/testwire"
)

func TestMeshArrivalNeverUsesSSH(t *testing.T) {
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/server" || r.Header.Get("Authorization") != "" {
			t.Errorf("unexpected probe: %s %v", r.URL, r.Header)
		}
		_, _ = w.Write([]byte(testwire.Server))
	}))
	testwire.MeshPeer(t, server.Listener.Addr().String())
	ssh := &fakeSSH{}
	options := Options{Run: ssh.run, Config: ssh.run}
	a, err := Open(t.Context(), Host("iroh://"+testwire.PeerID+"/work"), "/home", options)
	if err != nil {
		t.Fatal(err)
	}
	if a.Conn.MachineID() != testwire.PeerID || a.Conn.Local() {
		t.Fatal("lost mesh identity")
	}
	a.Close()
	if _, err = Open(t.Context(), Host("iroh://alias/work"), "", options); err == nil || len(ssh.calls) != 0 {
		t.Fatalf("fallback: %v %+v", err, ssh.calls)
	}
}

type fakeSSH struct {
	file   string
	failOn string
	calls  [][]string
	mu     sync.Mutex
	hang   bool
}

func (f *fakeSSH) run(ctx context.Context, args ...string) ([]byte, error) {
	f.mu.Lock()
	f.calls = append(f.calls, args)
	f.mu.Unlock()
	if f.hang {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	last := args[len(args)-1]
	switch {
	case f.failOn != "" && slices.Contains(args, f.failOn):
		return nil, errors.New("mux_client_forward: forwarding request failed")
	case strings.HasPrefix(last, "cat "):
		return []byte(f.file), nil
	}
	return nil, nil
}

func noConfig(context.Context, ...string) ([]byte, error) { return nil, errors.New("no config") }

func TestOpenForwardsOverTheMasterAndKeepsTheTokenOffArgv(t *testing.T) {
	ssh := &fakeSSH{file: `{"port": 4567, "token": "secret-token", "pid": 9}`}
	var got daemon.ConnectionSnapshot
	a, err := Open(t.Context(), "vassago", "/home/ana/.albedo", Options{Run: ssh.run, Config: noConfig, Connect: func(_ context.Context, s daemon.ConnectionSnapshot) (*daemon.Connection, error) {
		got = s
		return daemon.NewConnection(s, nil), nil
	}})
	if err != nil {
		t.Fatal(err)
	}
	if got.Token != "secret-token" || got.Port == 0 || got.Port == 4567 {
		t.Fatalf("attached to %+v, want the forwarded local port and the read token", got)
	}
	if len(ssh.calls) != 2 {
		t.Fatalf("ran %d ssh commands before closing, want read and forward: %q", len(ssh.calls), ssh.calls)
	}
	read, forward := ssh.calls[0], ssh.calls[1]
	if read[len(read)-1] != "cat '/home/ana/.albedo/daemon.json'" || read[len(read)-2] != "vassago" {
		t.Fatalf("read with %q", read)
	}
	for _, want := range []string{"BatchMode=yes", "ControlMaster=auto"} {
		if !slices.Contains(read, want) {
			t.Fatalf("read without %s: %q", want, read)
		}
	}
	spec := forward[slices.Index(forward, "-L")+1]
	if !slices.Contains(forward, "forward") || !strings.HasSuffix(spec, ":127.0.0.1:4567") {
		t.Fatalf("forwarded with %q", forward)
	}
	a.Close()
	a.Close() // a second close runs nothing more
	if len(ssh.calls) != 3 {
		t.Fatalf("close ran %d commands, want one cancel: %q", len(ssh.calls)-2, ssh.calls[2:])
	}
	cancel := ssh.calls[2]
	if !slices.Contains(cancel, "cancel") || cancel[slices.Index(cancel, "-L")+1] != spec {
		t.Fatalf("cancelled with %q, want the forward %s", cancel, spec)
	}
	for _, call := range ssh.calls {
		if strings.Contains(strings.Join(call, " "), "secret-token") {
			t.Fatalf("token on ssh argv: %q", call)
		}
	}
}

func TestOpenCancelsTheForwardWhenTheDaemonDoesNotAnswer(t *testing.T) {
	ssh := &fakeSSH{file: `{"port": 4567, "token": "t"}`}
	_, err := Open(t.Context(), "vassago", "", Options{Run: ssh.run, Config: noConfig, Connect: func(context.Context, daemon.ConnectionSnapshot) (*daemon.Connection, error) {
		return nil, errors.New("connection refused")
	}})
	if err == nil || !strings.Contains(err.Error(), "did not answer") {
		t.Fatalf("err = %v", err)
	}
	if read := ssh.calls[0]; read[len(read)-1] != "cat ~/.albedo/daemon.json" {
		t.Fatalf("read with %q", read)
	}
	if last := ssh.calls[len(ssh.calls)-1]; !slices.Contains(last, "cancel") {
		t.Fatalf("left the forward open: %q", ssh.calls)
	}
}

func TestOpenNamesAHostWithoutADaemon(t *testing.T) {
	for _, tc := range []struct {
		name, file string
	}{
		{name: "empty", file: ""},
		{name: "missing auth", file: `{"port": 1}`},
		{name: "bad port", file: `{"port": 0, "token": "t"}`},
	} {
		ssh := &fakeSSH{file: tc.file}
		_, err := Open(t.Context(), "vassago", "", Options{Run: ssh.run, Config: noConfig})
		if err == nil || !strings.Contains(err.Error(), "no albedo daemon is running on vassago") {
			t.Fatalf("%s: err = %v", tc.name, err)
		}
		if len(ssh.calls) != 1 {
			t.Fatalf("%s: went on past the read: %q", tc.name, ssh.calls)
		}
	}
}

func TestOpenGivesUpOnAHostThatNeverAnswers(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ssh := &fakeSSH{hang: true}
		ctx, cancel := context.WithTimeout(t.Context(), time.Second)
		defer cancel()
		_, err := Open(ctx, "vassago", "", Options{Run: ssh.run, Config: noConfig})
		if !errors.Is(err, context.DeadlineExceeded) || ctx.Err() == nil {
			t.Fatalf("Open returned %v with caller context %v, want caller deadline exceeded", err, ctx.Err())
		}
	})
}

func TestBaseArgsRideTheUsersControlPath(t *testing.T) {
	config := func(context.Context, ...string) ([]byte, error) {
		return []byte("hostname vassago\ncontrolpath /home/ana/.ssh/cm-vassago\ncontrolpersist 30m\n"), nil
	}
	args := baseArgs(t.Context(), "vassago", config)
	if !slices.Contains(args, "ControlPath=/home/ana/.ssh/cm-vassago") || !slices.Contains(args, "ControlPersist=30m") {
		t.Fatalf("args = %q", args)
	}
}
