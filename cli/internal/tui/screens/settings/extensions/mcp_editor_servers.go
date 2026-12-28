package extensions

import (
	"cmp"
	"fmt"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

// The /mcp page also lists the MCP servers an ACP session's editor supplied
// (GET /sessions/{id} acp.mcp_servers), after the configured ones. The editor
// owns them, so a row shows only the server's kind, origin, sign-in, the
// workspace that sign-in is for and why the session could not open it, and
// answers only ctrl+l, which signs in to one that has a sign-in through
// PUT /sessions/{id}/acp-mcp-sign-ins/{login_id}, and ctrl+u, which signs out
// of a signed-in one through DELETE /sessions/{id}/acp-mcp-servers/{name}/sign-in;
// the page never sees the server's URL.

// editorPrefix keeps an editor server's row id apart from a configured
// server's, whose names never hold a colon.
const editorPrefix = "editor:"

// editorItems are the rows of the editor's servers, in the order it supplied them.
func editorItems(servers []protocol.ACPMCPServerState) []capabilityItem {
	items := make([]capabilityItem, 0, len(servers))
	for i := range servers {
		server := &servers[i]
		items = append(items, capabilityItem{ID: editorPrefix + server.Name, Title: server.Name, Detail: editorPlace(*server), Editor: server})
	}
	return items
}

// editorPlace is the row's kind and origin.
func editorPlace(server protocol.ACPMCPServerState) string {
	if server.Kind == "stdio" {
		return "stdio · from the editor"
	}
	if server.Origin == nil {
		return server.Kind
	}
	return server.Kind + " · " + *server.Origin
}

// canSignInEditor is whether the row is an editor server whose sign-in albedo
// runs here, so it can sign in, or again.
func canSignInEditor(item capabilityItem) bool {
	return item.Editor != nil && item.Editor.Auth != nil && item.Editor.Auth.State != "unavailable"
}

// canSignOutEditor is whether the row is an editor server albedo keeps a
// sign-in record for, with tokens or, after a cancelled sign-in, without.
func canSignOutEditor(item capabilityItem) bool {
	return canSignInEditor(item) && item.Editor.Auth.Stored
}

// editorWorkspace is the workspace the server's sign-in is for, empty when it
// has none.
func editorWorkspace(item capabilityItem) string {
	if !canSignInEditor(item) {
		return ""
	}
	return chrome.HomePath(item.Editor.Auth.Workspace)
}

// editorSignInText is where the server's sign-in stands, or why it has none.
func editorSignInText(server protocol.ACPMCPServerState) string {
	switch {
	case server.Kind == "stdio":
		return "none · runs over stdio"
	case server.Auth == nil:
		return "none · the editor gives its credentials"
	case server.Auth.State == "needs_sign_in":
		text := "needs sign-in"
		if reason := chrome.Text(server.Auth.Reason); reason != "" {
			text += " · " + reason
		}
		return text
	case server.Auth.State == "signed_in":
		return "signed in"
	case server.Auth.State == "unavailable":
		return "none · " + cmp.Or(chrome.Text(server.Auth.Reason), "unavailable")
	}
	return "not asked for yet"
}

func (m *CapabilityPage) editorEntry(item capabilityItem) widgets.ListRow {
	lead := chrome.DefaultStyles.Faint.Render("editor")
	if item.Editor.Availability.State == "unavailable" {
		lead = chrome.DefaultStyles.Warning.Render("unavailable")
	}
	return widgets.ListRow{Key: item.ID, Lead: lead, Name: item.Title, Desc: item.Detail, Search: []string{chrome.Text(item.Editor.Origin), "editor"}, Detail: func(width int) []string { return m.editorDetails(item, width) }}
}

// editorDetails is the pane of an editor server: its kind, origin, sign-in
// and the workspace that sign-in is for, never its URL. A sign-in in flight
// and the reason the server did not open come first, where a short pane keeps them.
func (m *CapabilityPage) editorDetails(item capabilityItem, width int) []string {
	server := *item.Editor
	lines := widgets.PaneTitle(item.Title, "from the editor", width)
	signIn := m.signingIn(item)
	if signIn != nil {
		lines = append(lines, m.activeMCPSignInRows(signIn, width)...)
	}
	// A server waiting for its sign-in says so on its sign-in fact.
	waits := chrome.Text(server.Availability.Kind) == "sign_in" && server.Auth != nil
	if reason := cmp.Or(chrome.Text(server.Availability.Reason), chrome.Text(server.Availability.Kind)); server.Availability.State == "unavailable" && reason != "" && !waits {
		lines = append(lines, widgets.WholeFactRows("unavailable", reason, width)...)
	}
	lines = append(lines, widgets.FactRows("transport", server.Kind, width)...)
	if server.Origin != nil {
		lines = append(lines, widgets.FactRows("origin", *server.Origin, width)...)
	}
	if signIn == nil {
		lines = append(lines, widgets.FactRows("sign-in", editorSignInText(server), width)...)
		lines = append(lines, workspaceRows(editorWorkspace(item), width)...)
	}
	if server.Auth != nil && server.Auth.Issuer != nil {
		lines = append(lines, widgets.FactRows("issuer", *server.Auth.Issuer, width)...)
	}
	note := "The editor supplies this server; change it there."
	if canSignInEditor(item) {
		note += " One sign-in serves every session of this workspace whose editor supplies its URL."
	}
	return append(append(lines, ""), widgets.PaneNote(note, width)...)
}

// workspaceRows is the workspace a sign-in is for, whole; none for a server
// without a sign-in.
func workspaceRows(workspace string, width int) []string {
	if workspace == "" {
		return nil
	}
	return widgets.WholeFactRows("workspace", workspace, width)
}

// editorHints are the keys an editor server's row answers after select.
func (m *CapabilityPage) editorHints(item capabilityItem) []chrome.Hint {
	if m.SignIn != nil {
		return []chrome.Hint{{Key: "esc", Does: "cancel sign-in"}}
	}
	var hints []chrome.Hint
	switch {
	case canSignInEditor(item) && item.Editor.Auth.State == "signed_in":
		hints = append(hints, chrome.Hint{Key: "ctrl+l", Does: "sign in again"})
	case canSignInEditor(item):
		hints = append(hints, chrome.Hint{Key: "ctrl+l", Does: "sign in"})
	}
	if canSignOutEditor(item) {
		hints = append(hints, chrome.Hint{Key: "ctrl+u", Does: "sign out"})
	}
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
}

// editorKey answers ctrl+l and ctrl+u on an editor server's row, and nothing
// else: the editor owns the server. A sign-in in flight takes neither.
func (m *CapabilityPage) editorKey(key string, item capabilityItem) (CapabilityPage, tea.Cmd) {
	switch {
	case m.SignIn != nil:
	case key == "ctrl+l" && canSignInEditor(item):
		return m.startSignIn(item)
	case key == "ctrl+u" && canSignOutEditor(item):
		m.confirm.Ask(actionSignOut, item.ID, "sign out", fmt.Sprintf("Its tools stop working in every session of %s whose editor supplies this server until you sign in again. Sign out of %s?", editorWorkspace(item), item.Title))
	}
	return *m, nil
}
