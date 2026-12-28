package extensions

import (
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/testutil"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/property"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"
)

// homeWorkspace is the workspace the fixtures' sign-ins belong to, under
// the test's home so the pane shows it as ~/proj.
func homeWorkspace(tb testing.TB) (workspace, shown string) {
	tb.Helper()
	home := tb.TempDir()
	tb.Setenv("HOME", home)
	return home + "/proj", "~/proj"
}

// editorServer draws one server an editor may supply: stdio, HTTP with its
// credentials from the editor, or HTTP whose sign-in albedo runs, and whether
// the session opened it.
func editorServer(t *rapid.T, name, workspace string) protocol.ACPMCPServerState {
	origin := new("https://" + name + ".example")
	auth := func(state string) *protocol.ACPMCPServerAuth {
		return &protocol.ACPMCPServerAuth{State: state, Workspace: workspace}
	}
	var server protocol.ACPMCPServerState
	switch rapid.SampledFrom([]string{"stdio", "editor", "none", "needs_sign_in", "signed_in", "unavailable"}).Draw(t, "state") {
	case "stdio":
		server = protocol.ACPMCPServerState{Name: name, Kind: "stdio"}
	case "editor":
		server = protocol.ACPMCPServerState{Name: name, Kind: "http", Origin: origin}
	case "needs_sign_in":
		server = protocol.ACPMCPServerState{Name: name, Kind: "http", Origin: origin, Auth: auth("needs_sign_in")}
		server.Auth.Reason, server.Auth.Issuer = new("the server asks you to sign in"), new("https://auth.example")
		// A cancelled sign-in can leave a record without tokens.
		server.Auth.Stored = rapid.Bool().Draw(t, "stored")
	case "signed_in":
		server = protocol.ACPMCPServerState{Name: name, Kind: "http", Origin: origin, Auth: auth("signed_in")}
		server.Auth.Issuer, server.Auth.Stored = new("https://auth.example"), true
	case "unavailable":
		server = protocol.ACPMCPServerState{Name: name, Kind: "http", Origin: new("http://" + name + ".example"), Auth: auth("unavailable")}
		server.Auth.Reason = new("albedo signs in to a plain-http server only on this machine")
	default:
		server = protocol.ACPMCPServerState{Name: name, Kind: "http", Origin: origin, Auth: auth("none")}
	}
	switch rapid.SampledFrom([]string{"unknown", "open", "unavailable"}).Draw(t, "availability") {
	case "open":
		server.Availability = protocol.ACPMCPServerAvailability{State: "open"}
	case "unavailable":
		server.Availability = protocol.ACPMCPServerAvailability{State: "unavailable", Kind: new("refused"), Reason: new("the editor's credentials were refused (HTTP 401); update them in the editor")}
	default:
		server.Availability = protocol.ACPMCPServerAvailability{State: "unknown"}
	}
	return server
}

// The /mcp page lists the editor's servers after the configured ones. An
// editor server's row answers ctrl+l, which starts a sign-in when albedo
// signs in to the server here and none is in flight, and ctrl+u, which asks
// before signing out of one albedo keeps a sign-in record for, with tokens or
// not: no key toggles, edits, deletes or
// enables a server the editor owns. Its pane shows its origin, where its
// sign-in stands, the workspace the sign-in is for, and why the session could
// not open it.
func TestAnEditorServerRowSignsInAndOut(t *testing.T) {
	workspace, shown := homeWorkspace(t)
	property.Check(t, func(t *rapid.T) {
		configured := capsServers()
		count := rapid.IntRange(1, 3).Draw(t, "count")
		servers := make([]protocol.ACPMCPServerState, count)
		for i := range servers {
			servers[i] = editorServer(t, string(rune('a'+i)), workspace)
		}
		at := rapid.IntRange(0, count-1).Draw(t, "at")
		keys := []tea.Msg{}
		for range len(configured) + at {
			keys = append(keys, tea.KeyPressMsg{Code: tea.KeyDown})
		}
		m := capsModel("mcp", 140, 40, slices.Concat(configured, editorItems(servers)), true, nil, keys...)
		item, ok := m.current()
		if !ok || item.Editor == nil || item.Title != servers[at].Name {
			t.Fatalf("highlighted %+v, want editor server %q", item, servers[at].Name)
		}
		server := servers[at]
		pane := ansi.Strip(strings.Join(m.details(item, "", 80), "\n"))
		flat := strings.Join(strings.Fields(pane), " ")
		if origin := server.Origin; origin != nil && !strings.Contains(pane, *origin) {
			t.Fatalf("the pane lacks the origin %q:\n%s", *origin, pane)
		}
		if !strings.Contains(flat, editorSignInText(server)) {
			t.Fatalf("the pane lacks the sign-in %q:\n%s", editorSignInText(server), pane)
		}
		here := server.Auth != nil && server.Auth.State != "unavailable"
		if has := strings.Contains(flat, "workspace "+shown); has != here {
			t.Fatalf("the pane names the workspace %q: %v, want %v:\n%s", shown, has, here, pane)
		}
		if reason := chrome.Text(server.Availability.Reason); reason != "" && !strings.Contains(flat, reason) {
			t.Fatalf("the pane lacks the reason %q verbatim:\n%s", reason, pane)
		}
		key := rapid.SampledFrom([]tea.KeyPressMsg{
			{Code: tea.KeyEnter},
			{Code: tea.KeyEnter, Mod: tea.ModShift},
			{Code: 'e', Mod: tea.ModCtrl},
			{Code: 'x', Mod: tea.ModCtrl},
			{Code: 'd', Mod: tea.ModCtrl},
			{Code: 'g', Mod: tea.ModCtrl},
			{Code: 'u', Mod: tea.ModCtrl},
			{Code: 'l', Mod: tea.ModCtrl},
		}).Draw(t, "key")
		m, cmd := m.Update(key)
		signs := key.String() == "ctrl+l" && here
		asksOut := key.String() == "ctrl+u" && here && server.Auth.Stored
		if started := m.SignIn != nil && m.SignIn.Server == item.ID && cmd != nil; started != signs {
			t.Fatalf("%s on %+v started a sign-in: %v, want %v", key, server, started, signs)
		}
		if asked := m.Confirming() && m.confirm.What == actionSignOut && m.confirm.Target == item.ID; asked != asksOut {
			t.Fatalf("%s on %+v asked to sign out: %v, want %v", key, server, asked, asksOut)
		}
		if asksOut && !strings.Contains(m.confirm.Prompt, shown) {
			t.Fatalf("the question %q does not name the workspace %q", m.confirm.Prompt, shown)
		}
		if m.Form != nil || m.Saving {
			t.Fatalf("%s on an editor server opened a form or saved", key)
		}
	})
}

// The keys of an editor server's row follow its sign-in: sign in when it
// needs one or has none, sign in again once signed in, sign out while a
// record is stored, nothing for a server whose credentials the editor gives
// or that albedo does not sign in to here.
func TestAnEditorServerHintsFollowItsSignIn(t *testing.T) {
	for _, tc := range []struct {
		auth *protocol.ACPMCPServerAuth
		want string
	}{
		{nil, "ctrl+r refresh · esc back"},
		{&protocol.ACPMCPServerAuth{State: "unavailable", Workspace: "/w"}, "ctrl+r refresh · esc back"},
		{&protocol.ACPMCPServerAuth{State: "none", Workspace: "/w"}, "ctrl+l sign in"},
		{&protocol.ACPMCPServerAuth{State: "needs_sign_in", Workspace: "/w"}, "ctrl+l sign in · ctrl+r"},
		{&protocol.ACPMCPServerAuth{State: "needs_sign_in", Workspace: "/w", Stored: true}, "ctrl+l sign in · ctrl+u sign out"},
		{&protocol.ACPMCPServerAuth{State: "signed_in", Workspace: "/w", Stored: true}, "ctrl+l sign in again · ctrl+u sign out"},
	} {
		items := editorItems([]protocol.ACPMCPServerState{{Name: "wiki", Kind: "http", Origin: new("https://wiki.example"), Auth: tc.auth}})
		m := capsModel("mcp", 140, 40, items, true, nil)
		item, _ := m.current()
		var keys []string
		for _, hint := range m.editorHints(item) {
			keys = append(keys, hint.Key+" "+hint.Does)
		}
		if got := strings.Join(keys, " · "); !strings.HasPrefix(got, tc.want) {
			t.Fatalf("auth %+v: hints %q, want them to start %q", tc.auth, got, tc.want)
		}
	}
}

// The reason an editor server did not open reads whole whatever its length
// and the width of the pane: the daemon's words are all the user has to act on.
func TestAnEditorServersReasonReadsWhole(t *testing.T) {
	reason := "/nonexistent/editor-mcp-with-a-long-name/bin/server is not a file, so the daemon could not start " + strings.Repeat("the server ", 12)
	server := protocol.ACPMCPServerState{Name: "tools", Kind: "stdio", Availability: protocol.ACPMCPServerAvailability{State: "unavailable", Kind: new("unstartable"), Reason: &reason}}
	m := capsModel("mcp", 120, 30, editorItems([]protocol.ACPMCPServerState{server}), true, nil)
	item, _ := m.current()
	for _, width := range []int{30, 44, 70} {
		pane := strings.Join(strings.Fields(ansi.Strip(strings.Join(m.details(item, "", width), "\n"))), "")
		if !strings.Contains(pane, strings.Join(strings.Fields(reason), "")) {
			t.Fatalf("at width %d the pane cuts the reason:\n%s", width, pane)
		}
	}
}

// A server the preparation found waiting for a sign-in says so once, on its
// sign-in fact, not again as the reason it is unavailable.
func TestAServerWaitingForASignInSaysSoOnce(t *testing.T) {
	asks := "the server asks you to sign in"
	server := protocol.ACPMCPServerState{Name: "web", Kind: "http", Origin: new("https://web.example"), Auth: &protocol.ACPMCPServerAuth{State: "needs_sign_in", Reason: &asks, Workspace: "/work"}, Availability: protocol.ACPMCPServerAvailability{State: "unavailable", Kind: new("sign_in"), Reason: &asks}}
	m := capsModel("mcp", 120, 30, editorItems([]protocol.ACPMCPServerState{server}), true, nil)
	item, _ := m.current()
	pane := strings.Join(strings.Fields(ansi.Strip(strings.Join(m.details(item, "", 70), "\n"))), " ")
	if strings.Count(pane, asks) != 1 {
		t.Fatalf("the pane says %q %d times:\n%s", asks, strings.Count(pane, asks), pane)
	}
}

// A sign-in in flight names the workspace it is for.
func TestASignInInFlightNamesItsWorkspace(t *testing.T) {
	workspace, shown := homeWorkspace(t)
	servers := []protocol.ACPMCPServerState{{Name: "wiki", Kind: "http", Origin: new("https://wiki.example"), Auth: &protocol.ACPMCPServerAuth{State: "needs_sign_in", Workspace: workspace}}}
	m := capsModel("mcp", 120, 30, editorItems(servers), true, nil)
	m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	m, _ = m.Update(mcpSignInStartedMsg{Server: "editor:wiki", Started: daemon.StartedSignIn{ID: "login-1", URL: "https://auth.example/authorize"}})
	item, _ := m.current()
	if pane := strings.Join(strings.Fields(ansi.Strip(strings.Join(m.details(item, "", 80), "\n"))), " "); !strings.Contains(pane, "workspace "+shown) {
		t.Fatalf("the signing-in pane does not name the workspace %q:\n%s", shown, pane)
	}
}

// The notice that a sign-in finished names the workspace it is for.
func TestAnEditorSignInsCompletionNamesItsWorkspace(t *testing.T) {
	workspace, shown := homeWorkspace(t)
	servers := []protocol.ACPMCPServerState{{Name: "wiki", Kind: "http", Origin: new("https://wiki.example"), Auth: &protocol.ACPMCPServerAuth{State: "needs_sign_in", Workspace: workspace}}}
	m := capsModel("mcp", 120, 30, editorItems(servers), true, nil)
	m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	m, _ = m.Update(mcpSignInStartedMsg{Server: "editor:wiki", Started: daemon.StartedSignIn{ID: "login-1", URL: "https://auth.example/authorize"}})
	m, _ = m.Update(mcpSignInPolledMsg{ID: "login-1", Status: daemon.SignInStatus{State: "complete"}})
	if !strings.Contains(m.Notice, "wiki") || !strings.Contains(m.Notice, shown) {
		t.Fatalf("the notice %q does not name the server and its workspace %q", m.Notice, shown)
	}
}

// ctrl+u then enter on a signed-in editor server signs out by the session and
// the server's name, and the notice names the workspace that was signed out.
func TestAnEditorServerSignsOutBySessionAndName(t *testing.T) {
	workspace, shown := homeWorkspace(t)
	var asked []string
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.Method+" "+r.URL.Path)
		w.WriteHeader(http.StatusNoContent)
	})
	servers := []protocol.ACPMCPServerState{{Name: "wiki", Kind: "http", Origin: new("https://wiki.example"), Auth: &protocol.ACPMCPServerAuth{State: "signed_in", Workspace: workspace, Stored: true}}}
	m := capsModel("mcp", 120, 30, editorItems(servers), true, nil)
	m.Conn = conn
	m, _ = m.Update(tea.KeyPressMsg{Code: 'u', Mod: tea.ModCtrl})
	if !strings.Contains(m.confirm.Prompt, shown) {
		t.Fatalf("the question %q does not name the workspace %q", m.confirm.Prompt, shown)
	}
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	saved, ok := cmd().(capabilitySavedMsg)
	if !ok || saved.Err != nil {
		t.Fatalf("the sign-out did not finish: %+v", saved)
	}
	if want := []string{"DELETE /sessions/s/acp-mcp-servers/wiki/sign-in"}; !slices.Equal(asked, want) {
		t.Fatalf("asked %q, want %q", asked, want)
	}
	m, _ = m.Update(saved)
	if !strings.Contains(m.Notice, "wiki") || !strings.Contains(m.Notice, shown) {
		t.Fatalf("the notice %q does not name the server and its workspace %q", m.Notice, shown)
	}
}

// ctrl+l on an editor server starts its sign-in by the session and the
// server's name, the request the daemon's contract takes, and opens the
// authorization URL it answers with.
func TestAnEditorServerSignsInBySessionAndName(t *testing.T) {
	var asked []string
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		asked = append(asked, r.Method+" "+r.URL.Path+" "+string(body))
		id := strings.TrimPrefix(r.URL.Path, "/sessions/s/acp-mcp-sign-ins/")
		w.Header().Set("ETag", `"login-a"`)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(map[string]any{"id": id, "provider": "mcp-editor:https://docs.example", "url": "https://auth.example/authorize", "expires_at": "2026-10-04T00:00:00Z", "state": "waiting", "instructions": nil, "progress": "Waiting", "accounts": []any{}, "failure": nil})
	})
	servers := []protocol.ACPMCPServerState{{Name: "docs", Kind: "http", Origin: new("https://docs.example"), Auth: &protocol.ACPMCPServerAuth{State: "needs_sign_in"}}}
	m := capsModel("mcp", 120, 30, editorItems(servers), true, nil)
	m.Conn = conn
	m, cmd := m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	started, ok := cmd().(mcpSignInStartedMsg)
	if !ok || started.Err != nil || started.Server != "editor:docs" {
		t.Fatalf("the sign-in did not start: %+v", started)
	}
	if len(asked) != 1 || !strings.HasPrefix(asked[0], "PUT /sessions/s/acp-mcp-sign-ins/") || !strings.HasSuffix(asked[0], `{"flow":"browser","server":"docs"}`) {
		t.Fatalf("asked %q", asked)
	}
	m, cmd = m.Update(started)
	if m.SignIn == nil || m.SignIn.URL != "https://auth.example/authorize" || cmd == nil {
		t.Fatalf("the page does not follow the sign-in: %+v", m.SignIn)
	}
}

// A server the editor gave no origin reads as its kind, with no dangling
// separator.
func TestAnEditorServerWithoutAnOriginReadsAsItsKind(t *testing.T) {
	if got := editorPlace(protocol.ACPMCPServerState{Name: "docs", Kind: "http"}); got != "http" {
		t.Fatalf("place %q, want %q", got, "http")
	}
}

// The footer of an /mcp page whose extension is off says that the configured
// servers are off, and says nothing of the extension when the only rows are
// the editor's, which editor-mcp serves.
func TestTheMCPFooterNamesWhatIsOff(t *testing.T) {
	editor := capsEditorServers()
	for name, tc := range map[string]struct {
		kind  string
		items []capabilityItem
		want  string
	}{
		"configured and editor": {"mcp", slices.Concat(capsServers(), editor), "configured MCP servers are off"},
		"configured only":       {"mcp", capsServers(), "configured MCP servers are off"},
		"nothing listed":        {"mcp", nil, "configured MCP servers are off"},
		"editor only":           {"mcp", editor, "3 MCP servers"},
		"skills":                {"skills", capsSkills(), "extension is off"},
	} {
		t.Run(name, func(t *testing.T) {
			m := capsModel(tc.kind, 120, 30, tc.items, false, nil)
			status, _ := m.status()
			if got := ansi.Strip(status); got != tc.want {
				t.Fatalf("footer %q, want %q", got, tc.want)
			}
		})
	}
}
