package extensions

import (
	"errors"
	"slices"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// The capability pages' screenshot states: each page's list, filter, odd
// rows, confirmations, saves, forms, and load outcomes.
func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	shiftEnter := tea.KeyPressMsg{Code: tea.KeyEnter, Mod: tea.ModShift}
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	chord := func(r rune) tea.Msg { return tea.KeyPressMsg{Code: r, Mod: tea.ModCtrl} }
	typed := func(text string) []tea.Msg {
		var keys []tea.Msg
		for _, r := range text {
			keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
		}
		return keys
	}
	saveFailed := func(kind string, items []capabilityItem, keys ...tea.Msg) func(int, int) string {
		return func(w, h int) string {
			m := capsModel(kind, w, h, items, true, nil, keys...)
			m, _ = m.Update(capabilitySavedMsg{Gen: m.Generation, Err: errors.New("daemon refused the change")})
			return m.View()
		}
	}
	loading := func(kind string) func(int, int) string {
		return func(w, h int) string {
			m := NewCapabilityPage(nil, "s", kind)
			m.SetSize(w, h)
			return m.View()
		}
	}
	loadFailed := func(kind string) func(int, int) string {
		return func(w, h int) string {
			m := NewCapabilityPage(nil, "s", kind)
			m.SetSize(w, h)
			m, _ = m.Update(capabilityLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}
	}
	skills := capsSkills()
	servers := capsServers()
	editorServers := slices.Concat(servers, capsEditorServers())
	instructions := capsInstructions()
	right := tea.KeyPressMsg{Code: tea.KeyRight}
	up := tea.KeyPressMsg{Code: tea.KeyUp}
	stdio := slices.Concat([]tea.Msg{chord('o'), up, right, down}, typed("npx -y @modelcontextprotocol/server-filesystem /tmp/notes"), []tea.Msg{down, down}, typed("NOTES_ROOT=/tmp/notes LOG=warn"))
	socket := slices.Concat([]tea.Msg{chord('o'), up, right, right, down}, typed("/tmp/mcp.sock"))
	tuishots.Register("caps",
		tuishots.State{Name: "skills-list", View: capsShot("skills", skills, true, capsDiagnostics)},
		tuishots.State{Name: "skills-cursor-overridden", View: capsShot("skills", skills, true, nil, down)},
		tuishots.State{Name: "skills-cursor-shadowed", View: capsShot("skills", skills, true, nil, down, down, down)},
		tuishots.State{Name: "skills-cursor-invalid", View: capsShot("skills", skills, true, nil, down, down, down, down)},
		tuishots.State{Name: "skills-filtering", View: capsShot("skills", skills, true, nil, typed("notes")...)},
		tuishots.State{Name: "skills-no-match", View: capsShot("skills", skills, true, nil, typed("zzz")...)},
		tuishots.State{Name: "skills-confirm-global", View: capsShot("skills", skills, true, nil, enter)},
		tuishots.State{Name: "skills-confirm-session", View: capsShot("skills", skills, true, nil, shiftEnter)},
		tuishots.State{Name: "skills-confirm-follow-global", View: capsShot("skills", skills, true, nil, down, chord('x'))},
		tuishots.State{Name: "skills-saving", View: capsShot("skills", skills, true, nil, shiftEnter, enter)},
		tuishots.State{Name: "skills-save-failed", View: saveFailed("skills", skills, shiftEnter, enter)},
		tuishots.State{Name: "skills-extension-off", View: capsShot("skills", skills, false, nil)},
		tuishots.State{Name: "skills-confirm-extension", View: capsShot("skills", skills, false, nil, chord('t'))},
		tuishots.State{Name: "skills-notice", View: func(w, h int) string {
			m := capsModel("skills", w, h, skills, true, nil)
			m.Notice = "Saved. Reload the session to apply the selection."
			return m.View()
		}},
		tuishots.State{Name: "skills-loading", View: loading("skills")},
		tuishots.State{Name: "skills-empty", View: capsShot("skills", nil, true, nil)},
		tuishots.State{Name: "skills-load-failed", View: loadFailed("skills")},
		tuishots.State{Name: "instructions-list", View: capsShot("instructions", instructions, true, nil)},
		tuishots.State{Name: "instructions-no-match", View: capsShot("instructions", instructions, true, nil, typed("zzz")...)},
		tuishots.State{Name: "instructions-confirm-session", View: capsShot("instructions", instructions, true, nil, shiftEnter)},
		tuishots.State{Name: "instructions-empty", View: capsShot("instructions", nil, true, nil)},
		tuishots.State{Name: "instructions-loading", View: loading("instructions")},
		tuishots.State{Name: "instructions-load-failed", View: loadFailed("instructions")},
		tuishots.State{Name: "mcp-list", View: capsShot("mcp", servers, true, nil)},
		tuishots.State{Name: "mcp-cursor-disabled", View: capsShot("mcp", servers, true, nil, down)},
		tuishots.State{Name: "mcp-filtering", View: capsShot("mcp", servers, true, nil, typed("fil")...)},
		tuishots.State{Name: "mcp-no-match", View: capsShot("mcp", servers, true, nil, typed("zzz")...)},
		tuishots.State{Name: "mcp-confirm-global", View: capsShot("mcp", servers, true, nil, enter)},
		tuishots.State{Name: "mcp-confirm-session", View: capsShot("mcp", servers, true, nil, shiftEnter)},
		tuishots.State{Name: "mcp-enable-server", View: capsShot("mcp", servers, true, nil, down, chord('g'))},
		tuishots.State{Name: "mcp-form-add", View: capsShot("mcp", servers, true, nil, chord('o'))},
		tuishots.State{Name: "mcp-form-add-typed", View: capsShot("mcp", servers, true, nil, chord('o'), tea.KeyPressMsg{Code: tea.KeyExtended, Text: "http://127.0.0.1:9/mcp"})},
		tuishots.State{Name: "mcp-form-invalid", View: capsShot("mcp", servers, true, nil, chord('o'), chord('s'))},
		tuishots.State{Name: "mcp-form-edit", View: capsShot("mcp", servers, true, nil, chord('e'))},
		tuishots.State{Name: "mcp-form-saving", View: func(w, h int) string {
			m := capsModel("mcp", w, h, servers, true, nil, chord('o'), tea.KeyPressMsg{Code: tea.KeyExtended, Text: "http://127.0.0.1:9/mcp"}, chord('s'))
			return m.View()
		}},
		tuishots.State{Name: "mcp-form-save-failed", View: func(w, h int) string {
			m := capsModel("mcp", w, h, servers, true, nil, stdio...)
			m, _ = m.Update(capabilitySavedMsg{Gen: m.Generation, Err: &daemon.APIError{StatusCode: 422, Code: protocol.ProblemMcpServerUnstartable, Message: "MCP server 'filesystem' failed its connection check, so nothing was saved: the command npx is not on the daemon's PATH"}})
			return m.View()
		}},
		tuishots.State{Name: "mcp-enable-failed", View: func(w, h int) string {
			m := capsModel("mcp", w, h, servers, true, nil, tea.KeyPressMsg{Code: tea.KeyDown}, chord('g'))
			m, _ = m.Update(capabilitySavedMsg{Gen: m.Generation, Err: &daemon.APIError{StatusCode: 422, Code: protocol.ProblemMcpServerUnstartable, Message: "MCP server 'filesystem' failed its connection check, so nothing was saved: the command npx is not on the daemon's PATH, which holds /usr/bin, /bin, /usr/sbin and /sbin"}})
			return m.View()
		}},
		tuishots.State{Name: "mcp-confirm-delete", View: capsShot("mcp", servers, true, nil, chord('d'))},
		tuishots.State{Name: "mcp-delete-save-failed", View: saveFailed("mcp", servers, chord('d'), enter)},
		tuishots.State{Name: "mcp-confirm-extension", View: capsShot("mcp", servers, false, nil, chord('t'))},
		tuishots.State{Name: "mcp-extension-off", View: capsShot("mcp", servers, false, nil)},
		tuishots.State{Name: "mcp-empty", View: capsShot("mcp", nil, true, nil)},
		tuishots.State{Name: "mcp-loading", View: loading("mcp")},
		tuishots.State{Name: "mcp-load-failed", View: loadFailed("mcp")},
		tuishots.State{Name: "mcp-notice", View: func(w, h int) string {
			m := capsModel("mcp", w, h, servers, true, nil)
			m.Notice = "Saved filesystem. Reload the session to connect it."
			return m.View()
		}},
		tuishots.State{Name: "mcp-form-stdio", View: capsShot("mcp", servers, true, nil, stdio...)},
		tuishots.State{Name: "mcp-form-socket", View: capsShot("mcp", servers, true, nil, socket...)},
		tuishots.State{Name: "mcp-needs-sign-in", View: capsShot("mcp", capsOAuthServers(daemon.MCPAuth{State: "needs_sign_in", Reason: new("the server asks you to sign in")}), true, nil)},
		tuishots.State{Name: "mcp-signed-out", View: capsShot("mcp", capsOAuthServers(daemon.MCPAuth{State: "signed_out"}), true, nil)},
		tuishots.State{Name: "mcp-failure-text", View: func(w, h int) string {
			m := capsModel("mcp", w, h, servers, true, nil)
			m.Error = "Sign-in failed: refused \x1b]8;;https://evil.example\x07click here\x1b]8;;\x07 \x1b[31mred\u202etxt.exe\rback"
			return m.View()
		}},
		tuishots.State{Name: "mcp-signing-in", View: func(w, h int) string {
			m := capsModel("mcp", w, h, capsOAuthServers(daemon.MCPAuth{State: "needs_sign_in", Reason: new("the server asks you to sign in")}), true, nil, chord('l'))
			m, _ = m.Update(mcpSignInStartedMsg{Server: "docs", Started: daemon.StartedSignIn{ID: "login-1", URL: "https://auth.docs.example/authorize?response_type=code&client_id=client-1&resource=https%3A%2F%2Fdocs.example%2Fmcp"}})
			return m.View()
		}},
		tuishots.State{Name: "mcp-signed-in", View: capsShot("mcp", capsOAuthServers(daemon.MCPAuth{State: "signed_in", Account: new("ana@example.com"), Scope: new("read offline_access"), Client: new("registered"), ClientIssuer: new("https://auth.docs.example"), ExpiresAt: new(capsExpiry.Format(time.RFC3339))}), true, nil)},
		tuishots.State{Name: "mcp-oauth-off", View: capsShot("mcp", capsOAuthOffServers(), true, nil)},
		tuishots.State{Name: "mcp-step-up", View: capsShot("mcp", capsOAuthServers(daemon.MCPAuth{State: "signed_in", Account: new("ana@example.com"), StepUp: new("read offline_access admin"), ExpiresAt: new(capsExpiry.Format(time.RFC3339))}), true, nil)},
		tuishots.State{Name: "mcp-confirm-sign-out", View: capsShot("mcp", capsOAuthServers(daemon.MCPAuth{State: "signed_in", Account: new("ana@example.com"), ExpiresAt: new(capsExpiry.Format(time.RFC3339))}), true, nil, chord('u'))},
		tuishots.State{Name: "mcp-editor-needs-sign-in", View: capsShot("mcp", editorServers, true, nil, slices.Repeat([]tea.Msg{down}, len(servers))...)},
		tuishots.State{Name: "mcp-editor-credentials", View: capsShot("mcp", editorServers, true, nil, slices.Repeat([]tea.Msg{down}, len(servers)+1)...)},
		tuishots.State{Name: "mcp-editor-stdio", View: capsShot("mcp", editorServers, true, nil, slices.Repeat([]tea.Msg{down}, len(servers)+2)...)},
		tuishots.State{Name: "mcp-editor-signing-in", View: func(w, h int) string {
			m := capsModel("mcp", w, h, editorServers, true, nil, append(slices.Repeat([]tea.Msg{down}, len(servers)), chord('l'))...)
			m, _ = m.Update(mcpSignInStartedMsg{Server: "editor:wiki", Started: daemon.StartedSignIn{ID: "login-1", URL: "https://auth.wiki.example/authorize?response_type=code&client_id=client-1&resource=https%3A%2F%2Fwiki.example%2Fmcp"}})
			return m.View()
		}},
		tuishots.State{Name: "mcp-editor-signed-in", View: capsShot("mcp", slices.Concat(servers, editorItems([]protocol.ACPMCPServerState{{Name: "wiki", Kind: "http", Origin: new("https://wiki.example"), Auth: &protocol.ACPMCPServerAuth{State: "signed_in", Issuer: new("https://auth.wiki.example"), Workspace: "/work/proj", Stored: true}, Availability: protocol.ACPMCPServerAvailability{State: "open"}}})), true, nil, slices.Repeat([]tea.Msg{down}, len(servers))...)},
		tuishots.State{Name: "mcp-editor-confirm-sign-out", View: capsShot("mcp", slices.Concat(servers, editorItems([]protocol.ACPMCPServerState{{Name: "wiki", Kind: "http", Origin: new("https://wiki.example"), Auth: &protocol.ACPMCPServerAuth{State: "signed_in", Issuer: new("https://auth.wiki.example"), Workspace: "/work/proj", Stored: true}}})), true, nil, append(slices.Repeat([]tea.Msg{down}, len(servers)), chord('u'))...)},
		tuishots.State{Name: "mcp-editor-could-not-start", View: func(w, h int) string {
			m := capsModel("mcp", w, h, editorServers, true, nil, append(slices.Repeat([]tea.Msg{down}, len(servers)), chord('l'))...)
			m, _ = m.Update(mcpSignInStartedMsg{Server: "editor:wiki", Started: daemon.StartedSignIn{ID: "login-1", Failure: "client registration was refused (invalid_client_metadata: redirect_uris must use https)"}})
			return m.View()
		}},
		tuishots.State{Name: "mcp-editor-unfinished-sign-in", View: capsShot("mcp", slices.Concat(servers, editorItems([]protocol.ACPMCPServerState{{Name: "wiki", Kind: "http", Origin: new("https://wiki.example"), Auth: &protocol.ACPMCPServerAuth{State: "needs_sign_in", Reason: new("the server asks you to sign in"), Issuer: new("https://auth.wiki.example"), Workspace: "/work/proj", Stored: true}, Availability: protocol.ACPMCPServerAvailability{State: "unavailable", Kind: new("sign_in"), Reason: new("wiki is waiting for a sign-in")}}})), true, nil, slices.Repeat([]tea.Msg{down}, len(servers))...)},
		tuishots.State{Name: "mcp-editor-plain-http", View: capsShot("mcp", slices.Concat(servers, editorItems([]protocol.ACPMCPServerState{{Name: "lab", Kind: "http", Origin: new("http://198.51.100.7:8080"), Auth: &protocol.ACPMCPServerAuth{State: "unavailable", Reason: new("albedo signs in to a plain-http server only on this machine"), Workspace: "/work/proj"}, Availability: protocol.ACPMCPServerAvailability{State: "unavailable", Kind: new("sign_in"), Reason: new("albedo signs in to a plain-http server only on this machine")}}})), true, nil, slices.Repeat([]tea.Msg{down}, len(servers))...)},
		tuishots.State{Name: "mcp-editor-refused", View: capsShot("mcp", editorServers, true, nil, slices.Repeat([]tea.Msg{down}, len(servers)+1)...)},
		tuishots.State{Name: "mcp-editor-unstartable", View: capsShot("mcp", editorServers, true, nil, slices.Repeat([]tea.Msg{down}, len(servers)+2)...)},
		tuishots.State{Name: "mcp-editor-only-extension-off", View: capsShot("mcp", capsEditorServers(), false, nil)},
	)
}

// capsEditorServers are an ACP session's editor servers, none of which the
// session could open: one that asks for a sign-in, one whose credentials the
// editor gives and the server refused, and a stdio one that did not start.
func capsEditorServers() []capabilityItem {
	return editorItems([]protocol.ACPMCPServerState{
		{Name: "wiki", Kind: "http", Origin: new("https://wiki.example"), Auth: &protocol.ACPMCPServerAuth{State: "needs_sign_in", Reason: new("the server asks you to sign in"), Issuer: new("https://auth.wiki.example"), Workspace: "/work/proj"}, Availability: protocol.ACPMCPServerAvailability{State: "unavailable", Kind: new("sign_in"), Reason: new("wiki is waiting for a sign-in")}},
		{Name: "tickets", Kind: "http", Origin: new("https://tickets.example:8443"), Availability: protocol.ACPMCPServerAvailability{State: "unavailable", Kind: new("refused"), Reason: new("the editor's credentials were refused (HTTP 401); update them in the editor")}},
		{Name: "notes", Kind: "stdio", Availability: protocol.ACPMCPServerAvailability{State: "unavailable", Kind: new("unstartable"), Reason: new("/nonexistent/editor-mcp is not a file")}},
	})
}

// capsModel is a loaded page of one kind with keys pressed on it.
func capsModel(kind string, width, height int, items []capabilityItem, extension bool, diagnostics []string, keys ...tea.Msg) CapabilityPage {
	m := NewCapabilityPage(nil, "s", kind)
	m.SetSize(width, height)
	m, _ = m.Update(capabilityLoadedMsg{Gen: m.Generation, ExtensionEnabled: extension, Revision: "rev", Diagnostics: diagnostics, Items: items})
	for _, key := range keys {
		m, _ = m.Update(key)
	}
	return m
}

func capsShot(kind string, items []capabilityItem, extension bool, diagnostics []string, keys ...tea.Msg) func(int, int) string {
	return func(width, height int) string {
		m := capsModel(kind, width, height, items, extension, diagnostics, keys...)
		return m.View()
	}
}

var capsDiagnostics = []string{"skipped one unreadable directory: ~/.agents/skills/old"}

func capsSkills() []capabilityItem {
	key := "draft"
	on, off := true, false
	return []capabilityItem{
		{ID: "enable-review", Title: "enable-review", Candidate: daemon.CatalogCandidate{ID: "enable-review", Source: "/work/.agents/skills/enable-review/SKILL.md", Description: "verify enabling the skills extension", PreferenceKey: &key, Valid: true, EffectiveEnabled: true, Eligible: true, GlobalPreference: &on}},
		{ID: "lint-rules", Title: "lint-rules", Candidate: daemon.CatalogCandidate{ID: "lint-rules", Source: "/home/dawn/.agents/skills/lint-rules/SKILL.md", Description: "house lint rules for go, kept quiet on generated code", PreferenceKey: &key, Valid: true, GlobalPreference: &on, SessionOverride: &off, Eligible: false}},
		{ID: "release-notes", Title: "release-notes", Candidate: daemon.CatalogCandidate{ID: "release-notes", Source: "/home/dawn/.agents/skills/release-notes/SKILL.md", Description: "draft changelog entries from commits", PreferenceKey: &key, Valid: true, GlobalPreference: &off, SessionOverride: &on, EffectiveEnabled: true, Eligible: true}},
		{ID: "tangled", Title: "tangled", Candidate: daemon.CatalogCandidate{ID: "tangled", Source: "/home/dawn/.agents/skills/tangled/SKILL.md", Description: "tg cli for tangled tasks", PreferenceKey: &key, Valid: true, ShadowedBy: new("tangled-local"), GlobalPreference: &on}},
		{ID: "broken", Title: "broken", Candidate: daemon.CatalogCandidate{ID: "broken", Source: "/work/.agents/skills/broken/SKILL.md", Description: "missing frontmatter", Valid: false, Diagnostic: &protocol.SafeReason{Detail: "frontmatter has no name"}}},
	}
}

func capsInstructions() []capabilityItem {
	key := "agents"
	on := true
	return []capabilityItem{
		{ID: "AGENTS.md", Title: "AGENTS.md", Candidate: daemon.CatalogCandidate{ID: "AGENTS.md", Source: "/work/AGENTS.md", Description: "workspace conventions", PreferenceKey: &key, Valid: true, GlobalPreference: &on, EffectiveEnabled: true, Eligible: true}},
		{ID: "CLAUDE.md", Title: "CLAUDE.md", Candidate: daemon.CatalogCandidate{ID: "CLAUDE.md", Source: "/home/dawn/.claude/CLAUDE.md", Description: "personal notes, shadowed by AGENTS.md", PreferenceKey: &key, Valid: true, ShadowedBy: new("AGENTS.md")}},
	}
}

var capsExpiry = time.Date(2026, 10, 14, 15, 42, 0, 0, time.Local)

// capsOAuthServers are the servers with docs signing in through OAuth.
func capsOAuthServers(auth daemon.MCPAuth) []capabilityItem {
	items := capsServers()
	items[0].Secrets = daemon.MCPSecretNames{Auth: auth}
	return items
}

// capsOAuthOffServers has docs configured with oauth: false and no bearer token.
func capsOAuthOffServers() []capabilityItem {
	items := capsServers()
	off := false
	items[0].Server.OAuth = &off
	items[0].Secrets = daemon.MCPSecretNames{}
	return items
}

func capsServers() []capabilityItem {
	on, off := true, false
	return []capabilityItem{
		{ID: "docs", Title: "docs", Detail: "http · https://docs.example/mcp", Server: config.MCPServer{Type: "http", URL: "https://docs.example/mcp", Enabled: &on, StartupTimeoutMs: 8000}, Secrets: daemon.MCPSecretNames{BearerToken: true, Headers: []string{"X-Team"}}},
		{ID: "filesystem", Title: "filesystem", Detail: "stdio · npx", Server: config.MCPServer{Type: "stdio", Command: "npx", Args: []string{"-y", "@modelcontextprotocol/server-filesystem", "/tmp/notes"}, Enabled: &off, EnabledTools: []string{"read_file"}}},
		{ID: "local", Title: "local", Detail: "http · http://127.0.0.1:8787/mcp", Server: config.MCPServer{Type: "http", URL: "http://127.0.0.1:8787/mcp"}},
		{ID: "socket", Title: "socket", Detail: "socket · /tmp/mcp.sock", Server: config.MCPServer{Type: "socket", Socket: "/tmp/mcp.sock", Channel: true}},
	}
}
