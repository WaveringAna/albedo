package extensions

import (
	"encoding/json"
	"fmt"
	"net/http"
	"path"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/testutil"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/testutil/property"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"
)

func TestMCPOAuthDisabledDisablesSignIn(t *testing.T) {
	off := false
	on := true
	disabled := capabilityItem{
		ID:     "plain",
		Title:  "plain",
		Detail: "http · https://plain.example/mcp",
		Server: config.MCPServer{
			Type:  "http",
			URL:   "https://plain.example/mcp",
			OAuth: &off,
		},
		Secrets: daemon.MCPSecretNames{
			Auth: daemon.MCPAuth{State: "signed_in", Account: new("stale@example.com"), ClientIssuer: new("https://auth.example")},
		},
	}
	enabled := capabilityItem{
		ID:     "oauth",
		Title:  "oauth",
		Detail: "http · https://oauth.example/mcp",
		Server: config.MCPServer{
			Type:  "http",
			URL:   "https://oauth.example/mcp",
			OAuth: &on,
		},
	}
	defaulted := capabilityItem{
		ID:     "default",
		Title:  "default",
		Detail: "http · https://default.example/mcp",
		Server: config.MCPServer{
			Type: "http",
			URL:  "https://default.example/mcp",
		},
	}

	if canSignIn(disabled) {
		t.Fatal("oauth: false server must not be sign-in capable")
	}
	if !canSignIn(enabled) || !canSignIn(defaulted) {
		t.Fatal("oauth: true or omitted HTTP server must stay sign-in capable")
	}

	oauthRows := capabilityItem{ID: "oauth", Server: config.MCPServer{Type: "http", URL: "https://oauth.example/mcp", OAuth: &on}, Secrets: daemon.MCPSecretNames{Auth: daemon.MCPAuth{State: "signed_in", ClientIssuer: new("https://auth.example")}}}
	issuerRows := strings.Join((&CapabilityPage{}).signInRows(oauthRows, 60), "\n")
	if !strings.Contains(issuerRows, "issuer") || !strings.Contains(issuerRows, "https://auth.example") {
		t.Fatalf("configured OAuth issuer missing from sign-in rows: %q", issuerRows)
	}

	m := capsModel("mcp", 100, 30, []capabilityItem{disabled}, true, nil)
	if hints := m.signInHints(disabled); len(hints) != 0 {
		t.Fatalf("oauth: false server advertised sign-in hints: %+v", hints)
	}
	rows := strings.Join(m.signInRows(disabled, 60), "\n")
	if !strings.Contains(rows, "none") || strings.Contains(rows, "stale@example.com") {
		t.Fatalf("unexpected sign-in rows for oauth: false server: %q", rows)
	}

	// ctrl+l must not start a sign-in, and ctrl+u must not ask to sign out.
	m, cmd := m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	if m.SignIn != nil || cmd != nil {
		t.Fatalf("ctrl+l started sign-in for oauth: false server: %+v", m.SignIn)
	}
	m, cmd = m.Update(tea.KeyPressMsg{Code: 'u', Mod: tea.ModCtrl})
	if m.Confirming() || cmd != nil {
		t.Fatal("ctrl+u prompted sign-out for oauth: false server")
	}
}

// A sign-in the daemon ended as it started, as a refused client
// registration does, shows the daemon's reason at once and runs nothing, so
// no browser opens.
func TestASignInThatCouldNotStartSaysWhy(t *testing.T) {
	item := capabilityItem{ID: "oauth", Title: "oauth", Detail: "http · https://oauth.example/mcp", Server: config.MCPServer{Type: "http", URL: "https://oauth.example/mcp"}}
	m := capsModel("mcp", 120, 40, []capabilityItem{item}, true, nil)
	m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	reason := "client registration was refused (invalid_client_metadata)"
	m, cmd := m.Update(mcpSignInStartedMsg{Server: "oauth", Started: daemon.StartedSignIn{ID: "login-1", Failure: reason}})
	if m.SignIn != nil || !strings.Contains(m.Error, reason) || cmd != nil {
		t.Fatalf("sign-in %+v, error %q, a command ran: %v", m.SignIn, m.Error, cmd != nil)
	}
}

// A failure the daemon reports reaches the terminal as text: its escape
// sequences, control characters and direction marks are not written.
func TestAPageFailureWritesNoEscapes(t *testing.T) {
	m := capsModel("mcp", 120, 40, []capabilityItem{{ID: "docs", Title: "docs", Detail: "http · https://docs.example/mcp"}}, true, nil)
	m.Error = "refused \x1b]52;c;aGk=\a\x1b[31mred\u202eevil\rback"
	view := m.View()
	for _, hidden := range []string{"\x1b]52", "\a", "\u202e", "\r", "\x1b[31mred"} {
		if strings.Contains(view, hidden) {
			t.Fatalf("the page wrote %q: %q", hidden, view)
		}
	}
	if !strings.Contains(ansi.Strip(view), "refused") {
		t.Fatalf("the failure is not shown: %q", ansi.Strip(view))
	}
}

// loginDaemon answers the sign-in routes the /mcp page uses and lists the
// requests it got, each as "METHOD path".
func loginDaemon(t *testing.T) (*daemon.Connection, func() []string) {
	t.Helper()
	var asked []string
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.Method+" "+r.URL.Path)
		if r.Method == http.MethodDelete {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		w.Header().Set("ETag", `"login-a"`)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(map[string]any{"id": path.Base(r.URL.Path), "provider": "mcp:docs", "url": "https://auth.example/authorize", "expires_at": "2026-10-04T00:00:00Z", "state": "waiting", "instructions": nil, "progress": "Waiting", "accounts": []any{}, "failure": nil})
	})
	return conn, func() []string { return asked }
}

// signInRow is the one server a sign-in test signs in to: a configured
// docs server, or the editor's docs server.
func signInRow(editor bool) (items []capabilityItem, id string) {
	if editor {
		return editorItems([]protocol.ACPMCPServerState{{Name: "docs", Kind: "http", Origin: new("https://docs.example"), Auth: &protocol.ACPMCPServerAuth{State: "needs_sign_in", Workspace: "/work"}}}), "editor:docs"
	}
	return capsOAuthServers(daemon.MCPAuth{State: "needs_sign_in"})[:1], "docs"
}

// A sign-in the user leaves before the daemon answered is cancelled when its
// answer arrives, by esc or ctrl+c alike; otherwise the daemon's callback
// listener stays open until the login expires.
func TestALateStartOfALeftSignInIsCancelled(t *testing.T) {
	for _, editor := range []bool{false, true} {
		for _, leave := range []tea.KeyPressMsg{{Code: tea.KeyEscape}, {Code: 'c', Mod: tea.ModCtrl}} {
			t.Run(fmt.Sprintf("editor=%v/%s", editor, leave), func(t *testing.T) {
				conn, asked := loginDaemon(t)
				items, id := signInRow(editor)
				m := capsModel("mcp", 120, 30, items, true, nil)
				m.Conn = conn
				m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
				if m.SignIn == nil {
					t.Fatal("ctrl+l did not start a sign-in")
				}
				m, _ = m.Update(leave)
				if m.SignIn != nil {
					t.Fatalf("%s left the sign-in in flight: %+v", leave, m.SignIn)
				}
				m, cmd := m.Update(mcpSignInStartedMsg{Server: id, Started: daemon.StartedSignIn{ID: "login-late", URL: "https://auth.example/authorize"}})
				if cmd == nil {
					t.Fatal("a start that arrived after the user left was dropped, not cancelled")
				}
				cmd()
				if want := []string{"DELETE /auth/logins/login-late"}; !slices.Equal(asked(), want) {
					t.Fatalf("asked %q, want %q", asked(), want)
				}
				if m.SignIn != nil {
					t.Fatalf("the late start was adopted: %+v", m.SignIn)
				}
			})
		}
	}
}

// ctrl+c, like esc, cancels a sign-in that is waiting for the browser and
// leaves the page open.
func TestCtrlCCancelsASignInInFlight(t *testing.T) {
	conn, asked := loginDaemon(t)
	items, id := signInRow(true)
	m := capsModel("mcp", 120, 30, items, true, nil)
	m.Conn = conn
	m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	m, _ = m.Update(mcpSignInStartedMsg{Server: id, Started: daemon.StartedSignIn{ID: "login-1", URL: "https://auth.example/authorize"}})
	m, cmd := m.Update(tea.KeyPressMsg{Code: 'c', Mod: tea.ModCtrl})
	if m.SignIn != nil || cmd == nil {
		t.Fatalf("ctrl+c kept the sign-in %+v or sent nothing", m.SignIn)
	}
	if _, done := cmd().(CapabilityPageDoneMsg); done {
		t.Fatal("ctrl+c closed the page instead of cancelling the sign-in")
	}
	if want := []string{"DELETE /auth/logins/login-1"}; !slices.Equal(asked(), want) {
		t.Fatalf("asked %q, want %q", asked(), want)
	}
}

// A reload that no longer lists the signing-in server, or lists it at another
// origin, cancels the sign-in; one that lists it where it was keeps it.
func TestAReloadCancelsASignInWhoseServerChanged(t *testing.T) {
	moved := func(editor bool) []capabilityItem {
		items, _ := signInRow(editor)
		if editor {
			items[0].Editor.Origin = new("https://elsewhere.example")
		} else {
			items[0].Server.URL = "https://elsewhere.example/mcp"
		}
		return items
	}
	for _, editor := range []bool{false, true} {
		cases := map[string][]capabilityItem{"gone": nil, "moved": moved(editor), "same": nil}
		if editor {
			rehomed, _ := signInRow(true)
			rehomed[0].Editor.Auth.Workspace = "/elsewhere"
			cases["rehomed"] = rehomed
		}
		for name, reloaded := range cases {
			t.Run(fmt.Sprintf("editor=%v/%s", editor, name), func(t *testing.T) {
				conn, asked := loginDaemon(t)
				items, id := signInRow(editor)
				if name == "same" {
					reloaded, _ = signInRow(editor)
				}
				m := capsModel("mcp", 120, 30, items, true, nil)
				m.Conn = conn
				m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
				m, _ = m.Update(mcpSignInStartedMsg{Server: id, Started: daemon.StartedSignIn{ID: "login-1", URL: "https://auth.example/authorize"}})
				m, cmd := m.Update(capabilityLoadedMsg{Gen: m.Generation, ExtensionEnabled: true, Items: reloaded})
				if name == "same" {
					if m.SignIn == nil || cmd != nil {
						t.Fatalf("a reload that changed nothing dropped the sign-in: %+v", m.SignIn)
					}
					return
				}
				if m.SignIn != nil || cmd == nil || m.Notice == "" {
					t.Fatalf("the sign-in of a changed server survived the reload: %+v, notice %q", m.SignIn, m.Notice)
				}
				cmd()
				if want := []string{"DELETE /auth/logins/login-1"}; !slices.Equal(asked(), want) {
					t.Fatalf("asked %q, want %q", asked(), want)
				}
			})
		}
	}
}

// The link a sign-in in flight shows reads whole at any width, whichever
// kind of server it is for: the hyperlink rows, joined, are the URL.
func TestASignInShowsItsLinkWhole(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		editor := rapid.Bool().Draw(t, "editor")
		width := rapid.IntRange(24, 90).Draw(t, "width")
		url := "https://auth.example/authorize?" + rapid.StringMatching(`[a-z0-9=&%_-]{80,400}`).Draw(t, "query")
		items, id := signInRow(editor)
		m := capsModel("mcp", 120, 40, items, true, nil)
		m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
		m, _ = m.Update(mcpSignInStartedMsg{Server: id, Started: daemon.StartedSignIn{ID: "login-1", URL: url}})
		item, _ := m.current()
		var link strings.Builder
		for _, row := range m.details(item, "", width) {
			if strings.Contains(row, ansi.SetHyperlink(url, "id=albedo-link")) {
				link.WriteString(strings.TrimRight(ansi.Strip(row), " "))
			}
		}
		if link.String() != url {
			t.Fatalf("at width %d the pane shows %q, want the whole link %q", width, link.String(), url)
		}
	})
}

// An editor server's sign-in that could not start says why as a
// configured server's does, and runs nothing, so no browser opens.
func TestAnEditorSignInThatCouldNotStartSaysWhy(t *testing.T) {
	items, id := signInRow(true)
	m := capsModel("mcp", 120, 40, items, true, nil)
	m, _ = m.Update(tea.KeyPressMsg{Code: 'l', Mod: tea.ModCtrl})
	reason := "client registration was refused (invalid_client_metadata)"
	m, cmd := m.Update(mcpSignInStartedMsg{Server: id, Started: daemon.StartedSignIn{ID: "login-1", Failure: reason}})
	if m.SignIn != nil || !strings.Contains(m.Error, reason) || cmd != nil {
		t.Fatalf("sign-in %+v, error %q, a command ran: %v", m.SignIn, m.Error, cmd != nil)
	}
}
