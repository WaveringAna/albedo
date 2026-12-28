package accounts

import (
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

func init() {
	tool := daemon.SignIn{ID: "honcho", Label: "Honcho", Kind: "service", Detail: "conversation memory", Flows: []string{"browser"}}
	tools := func(m *Model) {
		m.destination = ToolSignIns
		m.SignIns = append(m.SignIns, tool)
	}
	tuishots.Register("settings",
		tuishots.State{Name: "tool-sign-ins", View: accountsShot(tools)},
		tuishots.State{Name: "empty", View: accountsShot(func(m *Model) { m.destination = ToolSignIns })},
		tuishots.State{Name: "error", View: accountsShot(func(m *Model) {
			m.destination = ToolSignIns
			m.loaded = false
			m.Error = "daemon connection unavailable"
		})},
		tuishots.State{Name: "device-code", View: accountsShot(func(m *Model) {
			tools(m)
			m.signInInline(tool.ID, "")
			*m, _ = m.Update(signInStartedMsg{Gen: m.Generation, ID: "device", URL: "https://app.honcho.dev/device"})
			*m, _ = m.Update(signInStatusMsg{Gen: m.Generation, ID: "device", State: "waiting", Instructions: "enter code DEMO-2468 at https://app.honcho.dev/device"})
		})},
		tuishots.State{Name: "sign-out", View: accountsShot(func(m *Model) {
			tools(m)
			m.Accounts = append(m.Accounts, daemon.Account{Provider: tool.ID, ID: "demo", Label: "demo account", Kind: "service", Source: "saved"})
		}, pickSelectMsg{ID: rowAccount + "demo"})},
	)
}

func init() {
	enter, esc := tea.KeyPressMsg{Code: tea.KeyEnter}, tea.KeyPressMsg{Code: tea.KeyEscape}
	tuishots.Register("terms",
		tuishots.State{Name: "sign-in-antigravity", View: termsSignInShot("antigravity")},
		tuishots.State{Name: "sign-in-claude", View: termsSignInShot("claude")},
		tuishots.State{Name: "sign-in-stray-key", View: termsSignInShot("claude", tea.KeyPressMsg{Code: 'x', Text: "x"})},
		tuishots.State{Name: "sign-in-anyway", View: termsSignInShot("claude", enter)},
		tuishots.State{Name: "sign-in-back", View: termsSignInShot("claude", esc)},
	)
}

// termsSignInShot starts provider's sign-in on the fixture login screen, whose
// sign-in carries its terms, then presses keys.
func termsSignInShot(provider string, keys ...tea.Msg) func(width, height int) string {
	return loginShot(func(m *Model) {
		login, _ := m.signInFor(provider)
		terms := tuishots.Terms(provider)
		login.Terms = &terms
		m.startSignIn(login)
	}, keys...)
}
