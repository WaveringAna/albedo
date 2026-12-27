// Only a control socket beside an injected local daemon can tell which
// requests carry local credentials and whether --on ever falls back.
package meshcmd_test

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/app"
	"albedo/cli/internal/cli"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/mesh"
	"albedo/cli/internal/terminal"
	"albedo/cli/internal/testutil/testwire"
)

func meshDependencies() cli.Dependencies {
	connect := func(context.Context) (*daemon.Connection, error) {
		return daemon.NewConnection(daemon.ConnectionSnapshot{Token: "local-token"}, nil), nil
	}
	return cli.Dependencies{Terminal: &terminal.Service{}, Application: &app.Service{Connect: connect}}
}

func TestMeshFirstSetupAndCommands(t *testing.T) {
	client := testwire.MeshControl(t, func(req mesh.Request, conn net.Conn) {
		switch req {
		case mesh.Request{Op: "invite"}:
			_, _ = io.WriteString(conn, `{"ok":true,"ticket":"ticket"}`+"\n")
		case mesh.Request{Op: "join", Ticket: "ticket"}:
			_, _ = io.WriteString(conn, `{"ok":true,"code":"123456"}`+"\n")
		case mesh.Request{Op: "accept", Code: "123456"}, mesh.Request{Op: "revoke", Name: "box"}:
			_, _ = io.WriteString(conn, `{"ok":true,"name":"box"}`+"\n")
		case mesh.Request{Op: "replicate"}:
			_, _ = io.WriteString(conn, `{"ok":true,"peers":["id"]}`+"\n")
		default:
			t.Errorf("unexpected request: %+v", req)
		}
	})
	flag := filepath.Join(client.Home, "mesh", "enabled")
	if err := os.Remove(flag); err != nil {
		t.Fatal(err)
	}
	for _, step := range []struct{ args, stdin, want string }{
		{"invite --name laptop --relay local", "", "ticket\n"},
		{"join", "ticket\n", "albedo accept 123456"},
		{"accept 123456", "", "accepted box"},
		{"revoke box --json", "", `"name":"box"`},
		{"mesh request", `{"op":"replicate"}`, `"peers":["id"]`},
	} {
		var out strings.Builder
		streams := cli.Streams{In: strings.NewReader(step.stdin), Out: &out, Err: io.Discard}
		err := cli.Execute(t.Context(), strings.Fields(step.args), meshDependencies(), streams)
		if err != nil || !strings.Contains(out.String(), step.want) {
			t.Fatalf("%s: %s, %v", step.args, out.String(), err)
		}
	}
	if err := client.Enable(mesh.Setup{Name: "other"}); err == nil {
		t.Fatal("overwrote first setup")
	}
	if err := client.Enable(mesh.Setup{Name: "laptop", Relay: "local"}); err != nil {
		t.Fatal(err)
	}
}

func TestMeshNeverActivatesOnReadOrInvalidSetup(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	deps := meshDependencies()
	deps.Application.Connect = func(context.Context) (*daemon.Connection, error) {
		panic("unexpected daemon start")
	}
	for _, args := range []string{
		"machines", "accept 123456", "revoke box", "sessions --on box", "sessions --on=",
		"join", "invite --name bad.name", "mesh request",
	} {
		streams := cli.Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
		err := cli.Execute(t.Context(), strings.Fields(args), deps, streams)
		if err == nil {
			t.Fatalf("%s succeeded", args)
		}
	}
	if _, err := os.Stat(filepath.Join(home, "mesh")); !os.IsNotExist(err) {
		t.Fatal("created mesh state")
	}
}

func TestMeshSelectionRoutesListAndResume(t *testing.T) {
	const id = "019c1234-5678-7000-8000-000000000001"
	session := testwire.Session(id, testwire.GenerationA, 0)
	peer := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" {
			t.Error("local token forwarded")
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/server":
			_, _ = io.WriteString(w, testwire.Server)
		case "/sessions":
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{session}, "next": nil})
		case "/settings":
			settings := testwire.Settings()
			settings["providers"].(map[string]any)["default_profile"] = "fixture"
			_ = json.NewEncoder(w).Encode(settings)
		case "/sessions/" + id:
			_ = json.NewEncoder(w).Encode(session)
		default:
			t.Errorf("unexpected path %s", r.URL.Path)
		}
	}))
	testwire.MeshPeer(t, peer.Listener.Addr().String())
	for _, args := range [][]string{
		{"--on", "box", "sessions", "--json"},
		{"sessions", "--on", testwire.PeerID, "--json"},
		{"resume", "--on", "box", id},
	} {
		root := cli.NewRoot
		if args[0] == "resume" {
			root = cli.TUIRoot
		}
		var out strings.Builder
		err := cli.ExecuteComponent(t.Context(), root, args, meshDependencies(), cli.Streams{Out: &out, Err: io.Discard})
		if err != nil || !strings.Contains(out.String(), id) {
			t.Fatalf("%v: %s, %v", args, out.String(), err)
		}
	}
	streams := cli.Streams{Out: io.Discard, Err: io.Discard}
	err := cli.Execute(t.Context(), []string{"sessions", "--on", "unknown"}, meshDependencies(), streams)
	if err == nil || !strings.Contains(err.Error(), "no paired machine") {
		t.Fatalf("unexpected fallback: %v", err)
	}
}
