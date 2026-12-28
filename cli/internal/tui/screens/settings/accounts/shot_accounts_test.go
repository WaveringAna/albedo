// The /accounts list in every state the design covers, for the shot
// gallery. A plain test run draws each state and writes nothing.
package accounts

import (
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

func init() {
	tuishots.Register("accounts",
		tuishots.State{Name: "today", View: accountsShot(func(m *Model) {
			m.Accounts = []daemon.Account{{Provider: "claude", ID: "real", Label: "Claude Pro/Max", Plan: new("Max"), Kind: "model", Source: "saved"}}
			m.Profiles.Providers = map[string]config.Settings{"claude": {Extension: "claude", Model: "claude-opus-4-5", Protocol: "chat_completions"}}
		})},
		tuishots.State{Name: "rotating", View: accountsShot(nil)},
		tuishots.State{Name: "rotating-spread", View: accountsShot(nil, tea.KeyPressMsg{Code: tea.KeyTab})},
		tuishots.State{Name: "rotating-second", View: accountsShot(func(m *Model) { focusLoginRow(m, "acct:work") })},
		tuishots.State{Name: "signing-in", View: accountsShot(func(m *Model) {
			m.Accounts = m.Accounts[:1:1]
			m.Accounts = append(m.Accounts, accountsFixture()[2])
			startInline(m, "claude", "")
		})},
		tuishots.State{Name: "signing-in-new-service", View: accountsShot(func(m *Model) { startInline(m, "kimi", "") })},
		tuishots.State{Name: "signing-in-url-typed", View: accountsShot(func(m *Model) { startInline(m, "claude", "") }, tuishots.TypedKeys("http://localhost:54545/callback?code=4/0AbCdEf&state=7f3c")...)},
		tuishots.State{Name: "signing-in-failed", View: accountsShot(func(m *Model) {
			startInline(m, "claude", "")
			*m, _ = m.Update(signInStatusMsg{ID: "login-1", Gen: m.Generation, State: "failed", Message: "The sign-in was denied in the browser (access_denied)."})
		})},
		tuishots.State{Name: "signed-in", View: accountsShot(func(m *Model) {
			startInline(m, "claude", "")
			added := daemon.Account{Provider: "claude", ID: "new", Label: "ana@valefar.dev", Plan: new("Pro"), Kind: "model", Source: "saved"}
			*m, _ = m.Update(signInStatusMsg{ID: "login-1", Gen: m.Generation, State: "complete", Accounts: []daemon.Account{added}})
		})},
		tuishots.State{Name: "sign-out-confirm", View: accountsShot(func(m *Model) { focusLoginRow(m, "acct:work") }, tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})},
		tuishots.State{Name: "sign-out-last", View: accountsShot(func(m *Model) { focusLoginRow(m, "acct:gpt") }, tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl})},
		tuishots.State{Name: "sign-out-failed", View: accountsShot(func(m *Model) {
			focusLoginRow(m, "acct:gpt")
			*m, _ = pressCtrl(*m, 'x')
			m.Error = "daemon connection unavailable"
		})},
		tuishots.State{Name: "signing-out", View: accountsShot(func(m *Model) {
			focusLoginRow(m, "acct:work")
			*m, _ = pressCtrl(*m, 'x')
			m.Step, m.listBusy = StepSaving, "signing out work@studio.io…"
		})},
		tuishots.State{Name: "all-limited", View: accountsShot(func(m *Model) {
			m.Accounts[0].LimitedUntil = new(soon(40 * time.Minute))
		})},
		tuishots.State{Name: "needs-sign-in", View: accountsShot(func(m *Model) { m.Accounts[0].NeedsSignIn = true })},
		tuishots.State{Name: "sign-in-again", View: accountsShot(func(m *Model) {
			m.Accounts[0].NeedsSignIn = true
			startInline(m, "claude", "me")
		})},
		tuishots.State{Name: "nexus-key-expires", View: accountsShot(func(m *Model) { nexusAccount(m, soon(6*24*time.Hour+23*time.Hour)) })},
		tuishots.State{Name: "nexus-key-expired", View: accountsShot(func(m *Model) { nexusAccount(m, soon(-time.Hour)) })},
		tuishots.State{Name: "nexus-add-row", View: accountsShot(func(m *Model) {
			nexusAccount(m, soon(6*24*time.Hour))
			focusLoginRow(m, rowAdd+"nexus")
		})},
		tuishots.State{Name: "nexus-sign-out", View: accountsShot(func(m *Model) { nexusAccount(m, soon(6*24*time.Hour)) }, tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl})},
		tuishots.State{Name: "nexus-signing-in", View: accountsShot(func(m *Model) {
			nexusAccount(m, soon(6*24*time.Hour))
			startInline(m, "nexus", "")
		})},
		tuishots.State{Name: "api-keys", View: accountsShot(func(m *Model) {
			or, ms := "https://openrouter.ai/api/v1", "https://api.mistral.ai/v1"
			m.Accounts = append(m.Accounts[:1:1], m.Accounts[2],
				daemon.Account{Provider: "openai", ID: "or", Label: "openrouter-main", Kind: "key", Source: "saved", Endpoint: &or},
				daemon.Account{Provider: "mistral", ID: "ms", Label: "mistral", Kind: "key", Source: "saved", Endpoint: &ms},
				daemon.Account{Provider: "openai", ID: "env:OPENAI_API_KEY", Label: "$OPENAI_API_KEY", Detail: "api.openai.com", Kind: "key", Source: "env"},
			)
			m.buildChoosePicker()
			focusLoginRow(m, "acct:or")
		})},
		tuishots.State{Name: "api-key-env", View: accountsShot(func(m *Model) {
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "openai", ID: "env:OPENAI_API_KEY", Label: "$OPENAI_API_KEY", Detail: "api.openai.com", Kind: "key", Source: "env"})
			m.buildChoosePicker()
			focusLoginRow(m, "acct:env:OPENAI_API_KEY")
		})},
		tuishots.State{Name: "add-row", View: accountsShot(func(m *Model) { focusLoginRow(m, "add:claude") })},
		tuishots.State{Name: "more-row", View: accountsShot(func(m *Model) { focusLoginRow(m, "more:kimi") })},
		tuishots.State{Name: "key-providers", View: accountsShot(nil, pickSelectMsg{ID: rowKeys})},
		tuishots.State{Name: "albedo-row", View: accountsShot(func(m *Model) { focusLoginRow(m, rowNewKey+albedoRow) })},
		tuishots.State{Name: "agent-row", View: accountsShot(func(m *Model) { focusLoginRow(m, rowNewAgent+"add-agy") })},
		tuishots.State{Name: "agent-setups", View: accountsShot(func(m *Model) {
			agentProfile(m)
			m.MCPServers = map[string]config.MCPServer{
				"github": {Type: "http", URL: "https://api.githubcopilot.com/mcp/"},
				"files":  {Type: "stdio", Command: "npx", Args: []string{"-y", "@modelcontextprotocol/server-filesystem", "/srv"}},
			}
			m.buildChoosePicker()
			focusLoginRow(m, rowAgent+"agy")
		})},
		tuishots.State{Name: "agent-row-omp", View: accountsShot(func(m *Model) { focusLoginRow(m, rowNewAgent+"add-omp") })},
		tuishots.State{Name: "agent-setups-known", View: accountsShot(func(m *Model) {
			agentProfile(m)
			m.Profiles.Providers["omp"] = config.Settings{Extension: "acp", Model: "anthropic/claude-opus-5-5", Protocol: "responses", Agent: &config.Agent{Command: []string{"omp", "acp"}, Flavor: config.AgentOhMyPi}}
			m.buildChoosePicker()
			focusLoginRow(m, rowAgent+"omp")
		})},
		tuishots.State{Name: "advanced-row", View: accountsShot(func(m *Model) { focusLoginRow(m, "advanced") })},
		tuishots.State{Name: "advanced-open", View: accountsShot(func(m *Model) { *m, _ = m.Update(pickSelectMsg{ID: rowAdvanced}) })},
		tuishots.State{Name: "tool-sign-ins", View: accountsShot(func(m *Model) {
			m.SignIns = append(m.SignIns, daemon.SignIn{ID: "colab", Label: "Google Colab", Detail: "notebooks for tools", Kind: "service"})
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "colab", ID: "colab-1", Label: "ana@valefar", Kind: "service", Source: "saved"})
			m.buildChoosePicker()
			focusLoginRow(m, "acct:colab-1")
		})},
		tuishots.State{Name: "filter", View: accountsShot(nil, tuishots.TypedKeys("studio")...)},
		tuishots.State{Name: "rotation-saved", View: accountsShot(func(m *Model) {
			m.Status = "Claude: spread evenly. Each new session or agent starts on the next account and stays there."
		})},
		tuishots.State{Name: "error", View: accountsShot(func(m *Model) {
			m.Error = "daemon refused the change: the settings changed while this screen was open"
		})},
		tuishots.State{Name: "first-run", View: accountsFirstRun(nil)},
		tuishots.State{Name: "first-run-other", View: accountsFirstRun(func(m *Model) { m.firstCursor = len(m.firstRunRows()) - 1 })},
		tuishots.State{Name: "first-run-error", View: accountsFirstRun(func(m *Model) { m.Error = "daemon connection unavailable" })},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New(&daemon.Connection{}, "", nil)
			m.SetSize(width, height)
			return m.View()
		}},
	)
}

// shotNow is the clock fixtures read limits against.
var shotNow = time.Unix(946684800, 0)

func soon(d time.Duration) string { return shotNow.Add(d).Format(time.RFC3339) }

// accountsFixture is two Claude accounts, the second limited, and one
// ChatGPT account.
func accountsFixture() []daemon.Account {
	return []daemon.Account{
		{Provider: "claude", ID: "me", Label: "mayer@chernobog", Email: new("mayer@chernobog"), Plan: new("Max"), Kind: "model", Source: "saved", RotatedByProfiles: []string{"claude"}},
		{Provider: "claude", ID: "work", Label: "work@studio.io", Email: new("work@studio.io"), Plan: new("Pro"), Kind: "model", Source: "saved", LimitedUntil: new(soon(2 * time.Hour)), RotatedByProfiles: []string{"claude"}},
		{Provider: "codex", ID: "gpt", Label: "regent@hey.com", Plan: new("Pro"), Kind: "model", Source: "saved"},
	}
}

func nexusAccount(m *Model, expires string) {
	m.SignIns = append(m.SignIns, daemon.SignIn{ID: "nexus", Label: "Fireworks", Kind: "model", Flows: []string{"manual"}})
	m.Accounts = append(m.Accounts, daemon.Account{Provider: "nexus", ID: "cli:ana", Label: "ana@example.com", Kind: "model", Source: "saved", Endpoint: new("https://api.fireworks.ai/inference/v1"), ExpiresAt: &expires})
	m.buildChoosePicker()
	focusLoginRow(m, rowAccount+"cli:ana")
}

// accountsSignIns are the sign-ins the daemon offers in the fixtures.
func accountsSignIns() []daemon.SignIn {
	return []daemon.SignIn{
		{ID: "claude", Label: "Claude", Detail: "console billing or your subscription", Flows: []string{"browser", "manual"}},
		{ID: "codex", Label: "ChatGPT", Detail: "ChatGPT Plus or Pro", Flows: []string{"browser"}},
		{ID: "kimi", Label: "Kimi", Detail: "Kimi Code subscription", Flows: []string{"browser"}},
	}
}

// accountsModel is /accounts at a terminal size, listing the fixtures.
func accountsModel(width, height int) Model {
	m := New(&daemon.Connection{}, "", nil)
	m.now = func() time.Time { return shotNow }
	m.SetSize(width, height)
	profiles := config.Profiles{Active: "claude", Providers: map[string]config.Settings{
		"claude": {Extension: "claude", Model: "claude-opus-4-5", Protocol: "chat_completions", AccountIDs: []string{"me", "work"}, Rotation: "failover"},
		"codex":  {Extension: "codex", Model: "gpt-5-codex", Protocol: "responses"},
	}}
	listed := daemon.SignIns{Providers: accountsSignIns(), Accounts: accountsFixture()}
	m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: listed, Profiles: &profiles})
	return m
}

// startInline puts a sign-in in flight on the list, as if the daemon had
// answered with its link.
func startInline(m *Model, provider, account string) {
	m.openBrowser = func(string) {}
	m.signInInline(provider, account)
	*m, _ = m.Update(signInStartedMsg{Gen: m.Generation, ID: "login-1", ETag: `"l1"`, URL: "https://claude.ai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&response_type=code&state=7f3c"})
}

// accountsShot draws /accounts after setup and keys.
func accountsShot(setup func(*Model), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := accountsModel(width, height)
		if setup != nil {
			setup(&m)
			m.buildChoosePicker()
		}
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// accountsFirstRun is /accounts with nothing signed in and no setup.
func accountsFirstRun(setup func(*Model)) func(width, height int) string {
	return func(width, height int) string {
		m := New(&daemon.Connection{}, "", nil)
		m.SetSize(width, height)
		m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: daemon.SignIns{Providers: append(accountsSignIns(), daemon.SignIn{ID: "github-copilot", Label: "GitHub Copilot", Detail: "GitHub Copilot subscription", Kind: "model", Flows: []string{"browser"}}), Accounts: []daemon.Account{}}, Profiles: &config.Profiles{Providers: map[string]config.Settings{}}})
		if setup != nil {
			setup(&m)
		}
		return m.View()
	}
}
