// The advanced setups steps of /accounts in every state a person sees, for
// the shot gallery. A plain test run draws each state and writes nothing.
// The accounts list itself is in shot_accounts_test.go.
package accounts

import (
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

func init() {
	tuishots.Register("advanced",
		tuishots.State{Name: "provider-list", View: loginShot(nil)},
		tuishots.State{Name: "provider-filter", View: loginShot(nil, tuishots.TypedKeys("cla")...)},
		tuishots.State{Name: "provider-no-match", View: loginShot(nil, tuishots.TypedKeys("zzz")...)},
		tuishots.State{Name: "provider-remove-ask", View: loginShot(nil, tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl})},
		tuishots.State{Name: "provider-remove-stray-key", View: loginShot(nil, tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl}, tea.KeyPressMsg{Code: 'x', Text: "x"})},
		tuishots.State{Name: "provider-error", View: loginShot(func(m *Model) { m.Error = "daemon refused the change" })},
		tuishots.State{Name: "sign-in-flows", View: loginShot(func(m *Model) {
			login, _ := m.signInFor("claude")
			m.startSignIn(login)
		})},
		tuishots.State{Name: "sign-in-field", View: loginShot(func(m *Model) {
			m.LoginFields = []daemon.FormField{{Type: "secret", Name: "token", Label: "paste the token", Description: "from the provider's keys page"}}
			m.LoginFieldIndex = 0
			m.nextLoginField()
		})},
		tuishots.State{Name: "account-profile", View: loginShot(func(m *Model) { m.chooseAccount(m.Accounts[0]) })},
		tuishots.State{Name: "new-profile-name", View: loginShot(nil, pickSelectMsg{ID: "signin:claude"})},
		tuishots.State{Name: "new-profile-name-taken", View: loginShot(func(m *Model) { m.askProfileName("claude") }, append(tuishots.TypedKeys("work"), tea.KeyPressMsg{Code: tea.KeyEnter})...)},
		tuishots.State{Name: "account-new-profile-name", View: loginShot(func(m *Model) {
			m.chooseAccount(m.Accounts[0])
			*m, _ = m.Update(pickSelectMsg{ID: newProfileRow})
		})},
		tuishots.State{Name: "credential-chooser", View: loginShot(func(m *Model) { m.askProfileName("claude") }, tea.KeyPressMsg{Code: tea.KeyEnter})},
		tuishots.State{Name: "credential-edit", View: loginShot(func(m *Model) { focusLoginRow(m, "use:claude-team") }, tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})},
		tuishots.State{Name: "profile-hints", View: loginShot(func(m *Model) { focusLoginRow(m, "use:claude") })},
		tuishots.State{Name: "rename", View: loginShot(func(m *Model) { focusLoginRow(m, "use:claude") }, tea.KeyPressMsg{Code: 'r', Mod: tea.ModCtrl})},
		tuishots.State{Name: "rename-taken", View: loginShot(func(m *Model) { m.askRename("claude"); m.TextInput.SetValue("work") }, tea.KeyPressMsg{Code: tea.KeyEnter})},
		tuishots.State{Name: "new-profile-row", View: loginShot(func(m *Model) { focusLoginRow(m, "signin:kimi") })},
		tuishots.State{Name: "account-service", View: loginShot(func(m *Model) {
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "colab", ID: "acc-colab", Label: "ana@valefar", Kind: "service"})
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
		})},
		tuishots.State{Name: "add-provider-row", View: loginShot(func(m *Model) { focusLoginRow(m, "add-vertex") })},
		tuishots.State{Name: "profile-signed-out", View: loginShot(func(m *Model) {
			m.Accounts = nil
			m.buildChoosePicker()
			focusLoginRow(m, "use:claude")
		})},
		tuishots.State{Name: "api-key", View: loginShot(func(m *Model) { m.askAPIKey() }, tuishots.TypedKeys("sk-live-abc123")...)},
		tuishots.State{Name: "api-key-error", View: loginShot(func(m *Model) {
			m.askAPIKey()
			m.Error = "Enter an API key without spaces or control characters."
		})},
		tuishots.State{Name: "anthropic-gateway-row", View: loginShot(func(m *Model) { focusLoginRow(m, "add-anthropic-api") })},
		tuishots.State{Name: "anthropic-gateway-endpoint", View: loginShot(func(m *Model) {
			p, _ := customProviderByID("add-anthropic-api")
			m.Draft, m.Name = p.draft(), p.DefaultName
			m.askEndpoint()
		})},
		tuishots.State{Name: "anthropic-gateway-token", View: loginShot(func(m *Model) {
			p, _ := customProviderByID("add-anthropic-api")
			m.Draft, m.Name = p.draft(), p.DefaultName
			m.askAPIKey()
		}, tuishots.TypedKeys("gateway-secret-token")...)},
		tuishots.State{Name: "google-ai-studio-row", View: loginShot(func(m *Model) {
			m.chooseKeyProvider()
			focusLoginRow(m, "add-google-ai-studio")
		})},
		tuishots.State{Name: "google-ai-studio-endpoint", View: loginShot(func(m *Model) {
			p, _ := customProviderByID("add-google-ai-studio")
			m.Draft, m.Name = p.draft(), p.DefaultName
			m.askEndpoint()
		})},
		tuishots.State{Name: "google-ai-studio-key", View: loginShot(func(m *Model) {
			p, _ := customProviderByID("add-google-ai-studio")
			m.Draft, m.Name = p.draft(), p.DefaultName
			m.askAPIKey()
		})},
		tuishots.State{Name: "agent-add-row", View: loginShot(func(m *Model) { focusLoginRow(m, "add-agy") })},
		tuishots.State{Name: "agent-form-new", View: loginShot(agentShot("add-agy", nil))},
		tuishots.State{Name: "agent-form-omp", View: loginShot(agentShot("add-omp", nil), tea.KeyPressMsg{Code: tea.KeyDown})},
		tuishots.State{Name: "agent-form-other", View: loginShot(agentShot("add-acp", nil), tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: tea.KeyDown})},
		tuishots.State{Name: "agent-form-fallback", View: loginShot(agentShot("add-agy", func(m *Model) {
			m.Agent.Focus = len(agentFields) - 1
			m.Agent.FocusField(m.Agent.current())
		}), tea.KeyPressMsg{Code: tea.KeyRight})},
		tuishots.State{Name: "agent-form-error", View: loginShot(agentShot("add-acp", nil), tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl})},
		tuishots.State{Name: "agent-asking", View: agentEnquiryShot(daemon.AgentEnquiry{State: "asking"})},
		tuishots.State{Name: "agent-signing-in", View: agentEnquiryShot(daemon.AgentEnquiry{State: "signing_in", Message: "the agent is not signed in and has opened its sign-in in a browser on the daemon's machine. Finish there. If no browser opened: Run `agy login` in a terminal on the daemon's machine, or `agy login --no-browser` when that machine has no browser."})},
		tuishots.State{Name: "agent-model", View: agentEnquiryShot(daemon.AgentEnquiry{State: "answered", Models: []daemon.AgentModel{
			{ID: "gemini-4-neon", Name: "Gemini 4 Neon"},
			{ID: "gemini-4-carbon", Name: "Gemini 4 Carbon"},
			{ID: "gemini-4-hydrogen", Name: "Gemini 4 Hydrogen"},
			{ID: "gemini-pro-orchestrator", Name: "Gemini Pro Orchestrator"},
			{ID: "claude-opus-5-5", Name: "Claude Opus 5.5"},
			{ID: "claude-sonnet-5-5", Name: "Claude Sonnet 5.5"},
		}})},
		tuishots.State{Name: "agent-unasked", View: agentEnquiryShot(daemon.AgentEnquiry{State: "failed", Message: "the agent's sign-in failed. Run `agy login` in a terminal on the daemon's machine, or `agy login --no-browser` when that machine has no browser. The agent said: Sign-in was cancelled."})},
		tuishots.State{Name: "agent-profile-pane", View: loginShot(func(m *Model) {
			agentProfile(m)
			m.buildChoosePicker()
			focusLoginRow(m, "use:agy")
		})},
		tuishots.State{Name: "agent-form-edit", View: loginShot(func(m *Model) {
			agentProfile(m)
			m.buildChoosePicker()
			focusLoginRow(m, "use:agy")
		}, tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})},
		tuishots.State{Name: "base-url", View: loginShot(func(m *Model) { m.Name = "work"; m.askEndpoint() })},
		tuishots.State{Name: "project", View: loginShot(func(m *Model) {
			m.Draft.Extension = "vertex"
			m.Name = "vertex"
			m.askProject()
		})},
		tuishots.State{Name: "protocol", View: loginShot(func(m *Model) {
			m.enterStep(StepProtocol)
			m.buildProtocolPicker()
		})},
		tuishots.State{Name: "browser-wait", View: loginShot(func(m *Model) {
			m.enterStep(StepOAuth)
			m.Status = "waiting for the browser…"
			m.SignInURL = "https://login.example/authorize?client_id=albedo&state=7f3c"
			m.LoginInstructions = "Finish sign-in in your browser."
		})},
		tuishots.State{Name: "browser-wait-long", View: loginShot(func(m *Model) {
			m.enterStep(StepOAuth)
			m.Status = "waiting for the browser…"
			m.SignInURL = "https://auth.example.com/oauth2/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&scope=openai+profile+email+offline_access&code_challenge=Zk3pQ9vXn2LrTfKc4NwZ8bHyD1sPaE6gJ3uVo5RiCnW&code_challenge_method=S256&state=7f3c9a1e"
			m.LoginInstructions = "Finish sign-in in your browser."
		})},
		tuishots.State{Name: "instructions-url-long", View: loginShot(func(m *Model) {
			m.enterStep(StepOAuth)
			m.LoginFlow = "manual"
			m.Status = "waiting for the pasted code"
			m.LoginInstructions = "Open https://auth.example.com/oauth2/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&scope=openai+profile+email+offline_access&code_challenge=Zk3pQ9vXn2LrTfKc4NwZ8bHyD1sPaE6gJ3uVo5RiCnW&code_challenge_method=S256&state=7f3c9a1e and enter ABCD-1234."
		})},
		tuishots.State{Name: "manual-code", View: loginShot(func(m *Model) {
			m.enterStep(StepOAuth)
			m.LoginFlow = "manual"
			m.Status = "waiting for the pasted code"
			m.LoginInstructions = "Open https://login.example/device and enter ABCD-1234."
		})},
		tuishots.State{Name: "models", View: loginShot(func(m *Model) {
			m.enterStep(StepModels)
			*m, _ = m.Update(loginModelsLoadedMsg{Gen: m.Generation, Models: []string{"gpt-5", "gpt-5-mini", "gpt-4.1"}})
		})},
		tuishots.State{Name: "models-loading", View: loginShot(func(m *Model) { m.enterStep(StepModels) })},
		tuishots.State{Name: "models-note", View: loginShot(func(m *Model) {
			m.enterStep(StepModels)
			*m, _ = m.Update(loginModelsLoadedMsg{Gen: m.Generation, Note: "No matching models in models.dev. Enter a model ID manually."})
		})},
		tuishots.State{Name: "saving", View: loginShot(func(m *Model) { m.enterStep(StepSaving) })},
		tuishots.State{Name: "provider-error-long", View: loginShot(func(m *Model) {
			m.Error = "Model settings error: the daemon refused the profile because its settings changed while this screen was open; re-read the settings and try again."
		})},
		tuishots.State{Name: "api-key-long", View: loginShot(func(m *Model) { m.askAPIKey() }, tuishots.TypedKeys("sk-proj-Q7vX2mLr9TfKc4NwZ8bHyD1sPaE6gJ3uVo5RiCnW0tMlYxF")...)},
		tuishots.State{Name: "base-url-long", View: loginShot(func(m *Model) { m.Name = "work"; m.askEndpoint() }, tuishots.TypedKeys("https://gateway.internal.example.com/openai/deployments/team-research/v1")...)},
		tuishots.State{Name: "browser-failed", View: loginShot(func(m *Model) {
			m.enterStep(StepOAuth)
			m.LoginID = "login-1"
			m.SignInURL = "https://login.example/authorize?client_id=albedo&state=7f3c"
			*m, _ = m.Update(signInStatusMsg{ID: "login-1", Gen: m.Generation, State: "failed", Message: "The sign-in was denied in the browser (access_denied)."})
		})},
		tuishots.State{Name: "chooser-none-ticked", View: loginShot(func(m *Model) {
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "claude", ID: "acc-2", Label: "ana@example.com", Detail: "Pro plan"})
			m.editCredential("claude-team")
		})},
		tuishots.State{Name: "chooser-two-ticked", View: loginShot(func(m *Model) {
			m.Accounts = append(m.Accounts, daemon.Account{Provider: "claude", ID: "acc-2", Label: "ana@example.com", Detail: "Pro plan"})
			m.editCredential("claude-team")
			m.toggleCredentialTick()
			focusLoginCredential(m, "bind:acc-2")
			m.toggleCredentialTick()
		})},
		tuishots.State{Name: "key-chooser-one-ticked", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.editCredential("work")
			m.toggleCredentialTick()
		})},
		tuishots.State{Name: "key-accounts", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
		})},
		tuishots.State{Name: "env-row-highlighted", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.buildChoosePicker()
			focusLoginRow(m, "account:3")
		})},
		tuishots.State{Name: "limited-key", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.Accounts[1].LimitedUntil = soon(time.Hour)
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
		})},
		tuishots.State{Name: "rotation-prompt", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			s := m.Profiles.Providers["work"]
			s.AccountID = nil
			s.AccountIDs = []string{"key-1", "key-2"}
			m.Profiles.Providers["work"] = s
			m.editCredential("work")
			m.addedCredential(daemon.Account{Provider: "openai", ID: "key-3", Label: "new team key", Kind: "key"})
		})},
		tuishots.State{Name: "rename-account", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
			*m, _ = pressCtrl(*m, 'r')
		})},
		tuishots.State{Name: "remove-account-in-rotation-confirm", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.Accounts[1].RotatedByProfiles = []string{"work", "backup"}
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
			*m, _ = pressCtrl(*m, 'd')
		})},
		tuishots.State{Name: "account-pinned", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.Accounts[1].SelectedByProfiles = []string{"work"}
			m.buildChoosePicker()
			focusLoginRow(m, "account:1")
			*m, _ = pressCtrl(*m, 'd')
		})},
		tuishots.State{Name: "remove-refused", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.Accounts[1].SelectedByProfiles = []string{"work"}
			listed := daemon.SignIns{Logins: m.SignIns, Accounts: m.Accounts}
			m.Removing = removal{Kind: "account", Provider: "openai", ID: "key-1", Label: "team"}
			m.enterStep(StepSaving)
			refused := &daemon.APIError{StatusCode: 409, Code: "account_in_use", Message: "Provider account is referenced by a saved profile."}
			*m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Mutation: true, Loaded: true, Listed: listed, Err: refused})
			focusLoginRow(m, "account:1")
		})},
		tuishots.State{Name: "profile-pane-rotating", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			s := m.Profiles.Providers["work"]
			s.AccountID, s.AccountIDs = nil, []string{"key-1", "key-2"}
			m.Profiles.Providers["work"] = s
			m.buildChoosePicker()
			focusLoginRow(m, "use:work")
		})},
		tuishots.State{Name: "profile-pane-pinned", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			m.buildChoosePicker()
			focusLoginRow(m, "use:work")
		})},
		tuishots.State{Name: "profile-pane-plain", View: loginShot(func(m *Model) {
			loginKeyAccounts(m)
			s := m.Profiles.Providers["work"]
			s.AccountID, s.HasKey = nil, false
			m.Profiles.Providers["work"] = s
			m.buildChoosePicker()
			focusLoginRow(m, "use:work")
		})},
		tuishots.State{Name: "removing", View: loginShot(func(m *Model) {
			m.Removing = removal{Kind: "account", Label: "mayer@chernobog"}
			m.enterStep(StepSaving)
		})},
	)
}

// loginModel is the login screen at a terminal size, listing the fixture
// providers, accounts and sign-ins it would list from the daemon.
func loginModel(width, height int) Model {
	m := New(&daemon.Connection{}, "", nil)
	m.now = func() time.Time { return shotNow }
	m.SetSize(width, height)
	profiles := config.Profiles{Active: "work", Providers: map[string]config.Settings{
		"work":        {Extension: "openai", Model: "gpt-5", BaseURL: "https://api.openai.com/v1", Protocol: "responses", HasKey: true},
		"claude":      {Extension: "claude", Model: "claude-sonnet-4", Protocol: "chat_completions"},
		"claude-team": {Extension: "claude", Model: "claude-opus-4", Protocol: "chat_completions"},
	}}
	listed := daemon.SignIns{
		Logins: []daemon.SignIn{
			{Provider: "claude", Label: "Claude", Detail: "console billing or your subscription", Protocol: "chat_completions", Flows: []string{"browser", "manual"}},
			{Provider: "kimi", Label: "Kimi", Detail: "Kimi Code subscription", Flows: []string{"browser"}},
		},
		Accounts: []daemon.Account{{Provider: "claude", ID: "acc-1", Label: "mayer@chernobog", Detail: "Max plan"}},
	}
	m, _ = m.Update(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: listed, Profiles: &profiles})
	return m
}

// enterStep moves the screen to a step the way a real transition does, so its
// input is sized for the question it now asks.
func (m *Model) enterStep(step LoginStep) {
	m.Step = step
	m.SetSize(m.Width, m.Height)
}

// loginShot draws the advanced setups screen after setup and keys.
func loginShot(setup func(*Model), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := loginModel(width, height)
		m.advanced = true
		m.backToChoose()
		if setup != nil {
			setup(&m)
		}
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// agentShot opens the agent form the way picking row and naming the setup
// does, then applies then to it.
func agentShot(row string, then func(*Model)) func(*Model) {
	return func(m *Model) {
		p, _ := customProviderByID(row)
		m.Draft, m.Name = p.draft(), p.DefaultName
		m.askEndpoint()
		if then != nil {
			then(m)
		}
	}
}

// agentEnquiryShot saves the agy form and shows what the daemon answered
// about asking its agent.
func agentEnquiryShot(enquiry daemon.AgentEnquiry) func(width, height int) string {
	return func(width, height int) string {
		m := loginModel(width, height)
		m.advanced = true
		m.backToChoose()
		agentShot("add-agy", nil)(&m)
		m, _ = m.Update(tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl})
		m, _ = m.Update(agentEnquiryMsg{Gen: m.Generation, Enquiry: enquiry})
		return m.View()
	}
}

// agentProfile saves a setup whose turns agy runs.
func agentProfile(m *Model) {
	m.Profiles.Providers["agy"] = config.Settings{Extension: "acp", Model: "gemini-4-hydrogen", Protocol: "responses", Agent: &config.Agent{
		Command: []string{"agy", "acp"}, Flavor: config.AgentAntigravity, Mode: "plan", Fallback: "claude",
		Env: map[string]*config.AgentValue{"GEMINI_API_KEY": {Value: "GEMINI_API_KEY", FromEnv: true}},
	}}
}

func loginKeyAccounts(m *Model) {
	endpoint := "https://api.openai.com/v1"
	m.Accounts = append(m.Accounts,
		daemon.Account{Provider: "openai", ID: "key-1", Label: "team", Detail: "api.openai.com", Kind: "key", Source: "saved", Endpoint: &endpoint},
		daemon.Account{Provider: "openai", ID: "key-2", Label: "backup", Detail: "api.openai.com", Kind: "key", Source: "saved", Endpoint: &endpoint},
		daemon.Account{Provider: "openai", ID: "env:OPENAI_API_KEY", Label: "$OPENAI_API_KEY", Detail: "api.openai.com", Kind: "key", Source: "env", Endpoint: &endpoint},
	)
	s := m.Profiles.Providers["work"]
	s.AccountID = &m.Accounts[1].ID
	m.Profiles.Providers["work"] = s
}
