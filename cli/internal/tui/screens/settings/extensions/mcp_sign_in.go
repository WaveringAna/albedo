package extensions

import (
	"context"
	"fmt"
	"strings"
	"time"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

// An MCP server that asks for OAuth signs in through the daemon's browser
// sign-in (PUT /auth/logins with provider mcp:<server>, or for an editor's
// server PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}); the page opens the
// authorize URL, shows it for a terminal without a browser, and polls until
// the daemon has the tokens.

const actionSignOut = "sign-out"

// mcpSignIn is the browser sign-in in flight for one server; Place is the
// URL or origin and Workspace the workspace (an editor server's only) it was
// started for, which a reload must still list.
type mcpSignIn struct {
	Server, Place, Workspace, ID, URL, Message string
}

type mcpSignInStartedMsg struct {
	Err     error
	Started daemon.StartedSignIn
	Server  string
}

type mcpSignInPolledMsg struct {
	Err    error
	ID     string
	Status daemon.SignInStatus
}

// signInPollEvery is how often the page asks whether the browser finished.
const signInPollEvery = time.Second

// canSignIn is whether the row is an HTTP server the user may sign in to.
func canSignIn(item capabilityItem) bool {
	return item.Server.Type == "http" &&
		(item.Server.OAuth == nil || *item.Server.OAuth) &&
		item.Server.BearerTokenEnvVar == "" &&
		!item.Secrets.BearerToken
}

func (m *CapabilityPage) startSignIn(item capabilityItem) (CapabilityPage, tea.Cmd) {
	m.Error, m.Notice = "", ""
	m.setSignIn(&mcpSignIn{Server: item.ID, Place: signInPlace(item), Workspace: editorWorkspace(item), Message: "starting the sign-in"})
	conn, sessionID, id, name, editor := m.Conn, m.SessionID, item.ID, item.Title, item.Editor != nil
	return *m, func() tea.Msg {
		var started daemon.StartedSignIn
		var err error
		if editor {
			started, err = daemon.StartEditorServerSignIn(context.Background(), conn, sessionID, name)
		} else {
			started, err = daemon.StartProviderLogin(context.Background(), conn, "mcp:"+id, "browser", nil)
		}
		return mcpSignInStartedMsg{Server: id, Started: started, Err: err}
	}
}

// signInPlace is where the row's sign-in happens: the configured server's
// URL or the editor server's origin.
func signInPlace(item capabilityItem) string {
	if item.Editor != nil {
		return chrome.Text(item.Editor.Origin)
	}
	return item.Server.URL
}

func (m *CapabilityPage) signInStarted(msg mcpSignInStartedMsg) (CapabilityPage, tea.Cmd) {
	if m.SignIn == nil || m.SignIn.Server != msg.Server || m.SignIn.ID != "" {
		if msg.Err != nil {
			return *m, nil
		}
		return *m, m.cancelLoginCmd(msg.Started.ID)
	}
	if msg.Err != nil {
		m.setSignIn(nil)
		m.Error = msg.Err.Error()
		return *m, nil
	}
	if msg.Started.Failure != "" {
		m.setSignIn(nil)
		m.Error = "Sign-in failed: " + msg.Started.Failure
		return *m, nil
	}
	m.setSignIn(&mcpSignIn{Server: msg.Server, Place: m.SignIn.Place, Workspace: m.SignIn.Workspace, ID: msg.Started.ID, URL: msg.Started.URL, Message: "waiting for the browser"})
	url, open := msg.Started.URL, m.openBrowser
	return *m, tea.Batch(func() tea.Msg {
		if open != nil {
			open(url)
		}
		return nil
	}, m.pollSignIn(msg.Started.ID))
}

func (m *CapabilityPage) pollSignIn(id string) tea.Cmd {
	conn := m.Conn
	return tea.Tick(signInPollEvery, func(time.Time) tea.Msg {
		status, err := daemon.PollSignIn(context.Background(), conn, id)
		return mcpSignInPolledMsg{ID: id, Status: status, Err: err}
	})
}

func (m *CapabilityPage) signInPolled(msg mcpSignInPolledMsg) (CapabilityPage, tea.Cmd) {
	if m.SignIn == nil || m.SignIn.ID != msg.ID {
		return *m, nil
	}
	if msg.Err != nil {
		m.setSignIn(nil)
		m.Error = msg.Err.Error()
		return *m, nil
	}
	switch msg.Status.State {
	case "waiting", "exchanging":
		if msg.Status.Message != "" {
			m.setSignIn(&mcpSignIn{Server: m.SignIn.Server, Place: m.SignIn.Place, Workspace: m.SignIn.Workspace, ID: msg.ID, URL: m.SignIn.URL, Message: msg.Status.Message})
		}
		return *m, m.pollSignIn(msg.ID)
	case "complete":
		m.Notice, m.noticeWarns = signedInNotice(m.SignIn), false
		m.setSignIn(nil)
		m.Loading, m.Generation = true, screenstate.NextGeneration()
		return *m, tea.Batch(m.loadCmd(m.Generation), func() tea.Msg { return CapabilityPageChangedMsg{} })
	default:
		m.Error = "Sign-in " + msg.Status.State + ": " + msg.Status.Message
		m.setSignIn(nil)
		return *m, nil
	}
}

// signedInNotice says which server was signed in to, and for which workspace
// when it is an editor's.
func signedInNotice(signIn *mcpSignIn) string {
	server := strings.TrimPrefix(signIn.Server, editorPrefix)
	if signIn.Workspace != "" {
		server += " for " + signIn.Workspace
	}
	return fmt.Sprintf("Signed in to %s. The session can use its tools on its next turn.", server)
}

// setSignIn replaces the sign-in in flight and redraws the rows whose pane
// shows it.
func (m *CapabilityPage) setSignIn(signIn *mcpSignIn) {
	m.SignIn = signIn
	m.refreshRows()
}

// cancelSignIn stops waiting for the browser and closes the daemon's
// listener; a start still in flight is cancelled when its answer arrives.
func (m *CapabilityPage) cancelSignIn() (CapabilityPage, tea.Cmd) {
	id := m.SignIn.ID
	m.setSignIn(nil)
	return *m, m.cancelLoginCmd(id)
}

// cancelLoginCmd closes the daemon's listener for login id; an empty id has none.
func (m *CapabilityPage) cancelLoginCmd(id string) tea.Cmd {
	if id == "" {
		return nil
	}
	conn := m.Conn
	return func() tea.Msg {
		_ = daemon.CancelSignIn(context.Background(), conn, id)
		return nil
	}
}

// reconcileSignIn cancels the sign-in in flight when a reload no longer lists
// its server at the place it started for.
func (m *CapabilityPage) reconcileSignIn() tea.Cmd {
	signIn := m.SignIn
	if signIn == nil {
		return nil
	}
	if item, ok := m.itemNamed(signIn.Server); ok && signInPlace(item) == signIn.Place && editorWorkspace(item) == signIn.Workspace {
		return nil
	}
	_, cmd := m.cancelSignIn()
	m.Notice, m.noticeWarns = "The sign-in stopped: its server changed.", true
	return cmd
}

func (m *CapabilityPage) signOutCmd(target string, gen int) tea.Cmd {
	conn, etag, sessionID := m.Conn, m.MCPETag, m.SessionID
	if item, ok := m.itemNamed(target); ok && item.Editor != nil {
		name, notice := item.Title, fmt.Sprintf("Signed out of %s for %s.", item.Title, editorWorkspace(item))
		return func() tea.Msg {
			err := daemon.SignOutEditorServer(context.Background(), conn, sessionID, name)
			return capabilitySavedMsg{Gen: gen, Err: err, Notice: notice}
		}
	}
	name := target
	return func() tea.Msg {
		err := daemon.SignOutMCP(context.Background(), conn, name, etag)
		return capabilitySavedMsg{Gen: gen, Err: err, Notice: "Signed out of " + name + "."}
	}
}

// signingIn is the sign-in in flight when it is the row's.
func (m *CapabilityPage) signingIn(item capabilityItem) *mcpSignIn {
	if m.SignIn != nil && m.SignIn.Server == item.ID {
		return m.SignIn
	}
	return nil
}

// signInRows are the pane's sign-in facts for an HTTP server: where its saved
// sign-in stands.
func (m *CapabilityPage) signInRows(item capabilityItem, width int) []string {
	if mcpOAuthDisabledWithoutBearer(item) {
		return widgets.FactRows("sign-in", "none", width)
	}
	if !canSignIn(item) {
		return nil
	}
	text, ok := mcpSignInStatusText(item.Secrets)
	if !ok {
		return nil
	}
	lines := widgets.FactRows("sign-in", text, width)
	if issuer := chrome.Text(item.Secrets.Auth.ClientIssuer); issuer != "" {
		lines = append(lines, widgets.FactRows("issuer", issuer, width)...)
	}
	if scope := chrome.Text(item.Secrets.Auth.StepUp); scope != "" {
		lines = append(lines, widgets.FactRows("needs", "wider access: "+scope, width)...)
	}
	return lines
}

// activeMCPSignInRows is the sign-in in flight: where it stands, its link
// whole for a terminal whose browser did not open, then the workspace it is
// for. A short pane cuts the rows after the link, never the link.
func (m *CapabilityPage) activeMCPSignInRows(signIn *mcpSignIn, width int) []string {
	lines := widgets.FactRows("sign-in", "signing in · "+signIn.Message, width)
	if signIn.URL == "" {
		return append(lines, workspaceRows(signIn.Workspace, width)...)
	}
	lead := "Open this page to sign in, or on another machine:"
	if m.openBrowser != nil {
		lead = "Your browser opened the sign-in page. If it didn't, or you're on another machine:"
	}
	lines = append(append(lines, widgets.PaneNote(lead, width)...), chrome.LinkRows(signIn.URL, width)...)
	return append(lines, workspaceRows(signIn.Workspace, width)...)
}

func mcpOAuthDisabledWithoutBearer(item capabilityItem) bool {
	return item.Server.OAuth != nil && !*item.Server.OAuth && item.Server.BearerTokenEnvVar == "" && !item.Secrets.BearerToken
}

func mcpSignInStatusText(secrets daemon.MCPSecretNames) (string, bool) {
	auth := secrets.Auth
	switch auth.State {
	case "signed_in":
		text := "signed in"
		if account := chrome.Text(auth.Account); account != "" {
			text += " as " + account
		}
		if expires, err := time.Parse(time.RFC3339, chrome.Text(auth.ExpiresAt)); err == nil {
			text += " · token renews " + expires.Local().Format("15:04")
		}
		return text, true
	case "needs_sign_in":
		text := "needs sign-in"
		if reason := chrome.Text(auth.Reason); reason != "" {
			text += " · " + reason
		}
		return text, true
	case "signed_out":
		return "signed out", true
	default:
		return "", false
	}
}

// signInHints are the sign-in keys the highlighted server answers.
func (m *CapabilityPage) signInHints(item capabilityItem) []chrome.Hint {
	switch {
	case m.SignIn != nil:
		return []chrome.Hint{{Key: "esc", Does: "cancel sign-in"}}
	case !canSignIn(item):
		return nil
	case item.Secrets.Auth.State == "signed_in" && chrome.Text(item.Secrets.Auth.StepUp) == "":
		return []chrome.Hint{{Key: "ctrl+l", Does: "sign in again"}, {Key: "ctrl+u", Does: "sign out"}}
	case item.Secrets.Auth.State == "signed_in":
		return []chrome.Hint{{Key: "ctrl+l", Does: "grant access"}, {Key: "ctrl+u", Does: "sign out"}}
	default:
		return []chrome.Hint{{Key: "ctrl+l", Does: "sign in"}}
	}
}
