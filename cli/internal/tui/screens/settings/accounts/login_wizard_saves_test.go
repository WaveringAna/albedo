// Each api-key and cloud provider row walks its own questions to a saved
// setup. A fake daemon answers the catalogue, key, and settings requests, so
// these check which questions each row asks and what setup it saves, without
// a real daemon or provider.
package accounts

import (
	"encoding/json"
	"io"
	"maps"
	"net/http"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"albedo/cli/internal/testutil"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/testwire"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// wizardDaemon records the key accounts the wizard saves and answers the
// catalogue with models.
type wizardDaemon struct {
	mu      sync.Mutex
	keys    []map[string]any
	patches []map[string]any
	models  []string
	// enquiries are the answers each agent enquiry gives, first to its PUT
	// and then to each read, the last one from then on. asked are the PUT
	// bodies, and cancelled the profiles whose enquiry was given up.
	enquiries [][]map[string]any
	asked     []map[string]any
	cancelled []string
	read      int
}

// enquiry is an agent enquiry's answer in state, saying message when it has
// one and naming models as id and the agent's name for it.
func enquiry(state, message string, models ...string) map[string]any {
	answer := map[string]any{"state": state, "message": nil, "models": []any{}}
	if message != "" {
		answer["message"] = message
	}
	listed := []any{}
	for i := 0; i+1 < len(models); i += 2 {
		listed = append(listed, map[string]any{"id": models[i], "name": models[i+1]})
	}
	answer["models"] = listed
	return answer
}

// enquire answers one request for the enquiry of the profile named name.
func (d *wizardDaemon) enquire(t *testing.T, w http.ResponseWriter, r *http.Request, name string) {
	t.Helper()
	d.mu.Lock()
	defer d.mu.Unlock()
	switch r.Method {
	case http.MethodDelete:
		d.cancelled = append(d.cancelled, name)
		w.WriteHeader(http.StatusNoContent)
		return
	case http.MethodPut:
		data, _ := io.ReadAll(r.Body)
		var body map[string]any
		if err := json.Unmarshal(data, &body); err != nil {
			t.Errorf("enquiry body is not JSON: %s", data)
		}
		d.asked = append(d.asked, body)
		d.read = 0
	case http.MethodGet:
		d.read++
	}
	if len(d.asked) == 0 || len(d.asked) > len(d.enquiries) {
		t.Errorf("unexpected enquiry request %s %s", r.Method, r.URL)
		w.WriteHeader(http.StatusNotFound)
		return
	}
	script := d.enquiries[len(d.asked)-1]
	answer := maps.Clone(script[min(d.read, len(script)-1)])
	answer["profile"] = name
	data, err := json.Marshal(answer)
	if err != nil {
		t.Errorf("enquiry answer is not JSON: %v", err)
	}
	_, _ = w.Write(data)
}

func (d *wizardDaemon) savedKeys() []map[string]any {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]map[string]any(nil), d.keys...)
}

func newWizardDaemon(t *testing.T, models ...string) (*wizardDaemon, *daemon.Connection) {
	t.Helper()
	fake := &wizardDaemon{models: models}
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPut && strings.HasPrefix(r.URL.Path, "/auth/keys/"):
			data, _ := io.ReadAll(r.Body)
			var body map[string]any
			if err := json.Unmarshal(data, &body); err != nil {
				t.Errorf("key body is not JSON: %s", data)
			}
			fake.mu.Lock()
			fake.keys = append(fake.keys, body)
			fake.mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": "saved-key", "provider": body["provider"], "label": "", "detail": "", "kind": "key", "source": "saved",
				"endpoint": body["endpoint"], "limited_until": nil, "email": nil, "plan": nil, "needs_sign_in": false, "expires_at": nil, "selected_by_profiles": []string{}, "rotated_by_profiles": []string{},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/models":
			items := []any{}
			for _, id := range fake.models {
				items = append(items, testwire.Model(id))
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"items": items, "next": nil})
		case r.Method == http.MethodPatch && r.URL.Path == "/settings/providers":
			data, _ := io.ReadAll(r.Body)
			var body map[string]any
			if err := json.Unmarshal(data, &body); err != nil {
				t.Errorf("settings body is not JSON: %s", data)
			}
			fake.mu.Lock()
			fake.patches = append(fake.patches, body)
			fake.mu.Unlock()
			_ = json.NewEncoder(w).Encode(testwire.SettingsChange("providers", map[string]any{"default_profile": nil, "profiles": map[string]any{}}))
		case strings.HasPrefix(r.URL.Path, "/agent-enquiries/"):
			fake.enquire(t, w, r, strings.TrimPrefix(r.URL.Path, "/agent-enquiries/"))
		case r.Method == http.MethodGet && r.URL.Path == "/auth":
			_ = json.NewEncoder(w).Encode(map[string]any{"providers": []any{}, "accounts": []any{}})
		case r.URL.Path == "/settings":
			_ = json.NewEncoder(w).Encode(testwire.Settings())
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	return fake, conn
}

// wizardRun drives a login screen and remembers the setup it saved.
type wizardRun struct {
	t     *testing.T
	m     Model
	saved *providerSavedMsg
}

// step runs msg and every command it leads to, feeding answers back.
func (r *wizardRun) step(msg tea.Msg) {
	r.t.Helper()
	queue := []tea.Msg{msg}
	for len(queue) > 0 {
		next := queue[0]
		queue = queue[1:]
		if saved, ok := next.(providerSavedMsg); ok {
			r.saved = &saved
		}
		var cmd tea.Cmd
		r.m, cmd = r.m.Update(next)
		queue = append(queue, wizardResults(cmd)...)
	}
}

// wizardResults runs cmd, dropping timers: a command still waiting after a
// moment is a cursor blink or a poll.
func wizardResults(cmd tea.Cmd) []tea.Msg {
	if cmd == nil {
		return nil
	}
	done := make(chan tea.Msg, 1)
	go func() { done <- cmd() }()
	var msg tea.Msg
	select {
	case msg = <-done:
	case <-time.After(2 * time.Second):
		return nil
	}
	switch msg := msg.(type) {
	case nil:
		return nil
	case tea.BatchMsg:
		var out []tea.Msg
		for _, c := range msg {
			out = append(out, wizardResults(c)...)
		}
		return out
	case DoneMsg:
		return nil
	}
	return []tea.Msg{msg}
}

// answer expects the screen to ask step, then types value and presses enter.
func (r *wizardRun) answer(step LoginStep, value string) {
	r.t.Helper()
	r.expect(step)
	r.m.TextInput.SetValue(value)
	r.step(tea.KeyPressMsg{Code: tea.KeyEnter})
}

func (r *wizardRun) pick(step LoginStep, id string) {
	r.t.Helper()
	r.expect(step)
	r.step(pickSelectMsg{ID: id})
}

func (r *wizardRun) expect(step LoginStep) {
	r.t.Helper()
	if r.m.Step != step {
		r.t.Fatalf("the wizard is on step %v, want %v (error %q)", r.m.Step, step, r.m.Error)
	}
}

func (r *wizardRun) result() config.Settings {
	r.t.Helper()
	if r.saved == nil || r.saved.Err != nil {
		r.t.Fatalf("the wizard did not save: %+v", r.saved)
	}
	return r.saved.Settings
}

func newWizardRun(t *testing.T, conn *daemon.Connection, hint string, extra ...map[string]config.Settings) *wizardRun {
	t.Helper()
	m := New(conn, hint, nil)
	m.SetSize(120, 40)
	run := &wizardRun{t: t, m: m}
	t.Cleanup(func() { _ = run.m.Close() })
	profiles := config.Profiles{Active: "work", ETag: `"providers-a"`, Providers: map[string]config.Settings{
		"work": {Extension: "openai", Model: "gpt-5", BaseURL: "https://api.openai.com/v1", Protocol: "responses", HasKey: true},
	}}
	for _, more := range extra {
		maps.Copy(profiles.Providers, more)
	}
	listed := daemon.SignIns{Providers: []daemon.SignIn{{ID: "claude", Label: "Claude", Flows: []string{"browser"}}}}
	run.step(signInsLoadedMsg{Gen: m.Generation, Loaded: true, Listed: listed, Profiles: &profiles})
	return run
}

// startKeyRow opens the api-key list, picks row, and names the setup.
func (r *wizardRun) startKeyRow(row, name string) {
	r.t.Helper()
	r.pick(StepChoose, "keys")
	r.pick(StepAddKey, row)
	r.answer(StepName, name)
}

func (r *wizardRun) manualModel(model string) {
	r.t.Helper()
	r.pick(StepModels, "manual")
	r.answer(StepModel, model)
}

func TestLoginWizardManualProviderChoosesItsProtocolAndPinsTheKey(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "wanderer")
	// The name hint names no saved setup or sign-in, so it asks for an endpoint.
	run.answer(StepBaseURL, "https://wanderer.example/v1")
	run.answer(StepAPIKey, "sk-wanderer")
	run.expect(StepProtocol)
	run.step(tea.KeyPressMsg{Code: tea.KeyDown})
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.manualModel("hermit-mini")
	got := run.result()
	if run.saved.Name != "wanderer" || got.Extension != "openai" || got.BaseURL != "https://wanderer.example/v1" || got.Protocol != "chat_completions" ||
		got.Model != "hermit-mini" || got.APIKey != "" || got.AccountID == nil || *got.AccountID != "saved-key" {
		t.Fatalf("saved %q as %+v", run.saved.Name, got)
	}
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["api_key"] != "sk-wanderer" || keys[0]["endpoint"] != "https://wanderer.example/v1" {
		t.Fatalf("saved keys %+v", keys)
	}
}

func TestLoginWizardCloudRowsSaveWithoutAKey(t *testing.T) {
	_, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "")
	run.startKeyRow("add-vertex", "vertex")
	run.answer(StepProject, "fixture-project")
	run.answer(StepLocation, "europe-west4")
	run.manualModel("gemini-fixture")
	if got := run.result(); got.Extension != "vertex" || got.Model != "gemini-fixture" || hasKey(got) || got.AccountID != nil ||
		chrome.Text(got.Project) != "fixture-project" || chrome.Text(got.Location) != "europe-west4" {
		t.Fatalf("vertex saved %+v", got)
	}

	// Blank answers leave Bedrock to the daemon host's AWS environment.
	run = newWizardRun(t, conn, "")
	run.startKeyRow("add-bedrock", "bedrock")
	run.answer(StepBaseURL, "")
	run.answer(StepAPIKey, "")
	run.manualModel("anthropic.claude-fixture")
	if got := run.result(); got.Extension != "bedrock" || got.BaseURL != "" || hasKey(got) || got.Project != nil {
		t.Fatalf("bedrock saved %+v", got)
	}
}

func TestLoginWizardKeyRowsKeepTheirDefaultEndpoint(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "")
	run.startKeyRow("add-opencode-go", "opencode-go")
	run.expect(StepBaseURL)
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.answer(StepAPIKey, "sk-go")
	run.manualModel("glm-fixture")
	const goEndpoint = "https://opencode.ai/inference/go/v1"
	if got := run.result(); got.Extension != "opencode-go" || got.BaseURL != goEndpoint || got.Protocol != "chat_completions" || got.AccountID == nil {
		t.Fatalf("opencode-go saved %+v", got)
	}
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["endpoint"] != goEndpoint {
		t.Fatalf("the key was not saved at the default endpoint: %+v", keys)
	}

	// Zen's free models need no key.
	run = newWizardRun(t, conn, "")
	run.startKeyRow("add-opencode-zen", "opencode-zen")
	run.expect(StepBaseURL)
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.answer(StepAPIKey, "")
	run.manualModel("glm-free")
	if got := run.result(); got.Extension != "opencode-zen" || got.BaseURL != "https://opencode.ai/zen/v1" || got.Protocol != "chat_completions" || hasKey(got) {
		t.Fatalf("opencode-zen saved %+v", got)
	}
}

// Another albedo has its own row in the sign-in list, which goes straight to
// its address and key.
func TestLoginWizardAlbedoRowAsksForAddressAndKey(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "")
	run.pick(StepChoose, rowNewKey+albedoRow)
	run.answer(StepName, "")
	run.answer(StepBaseURL, "http://mac:4318")
	run.answer(StepAPIKey, "far-key")
	run.manualModel("claude/fixture")
	if got := run.result(); run.saved.Name != "albedo" || got.Extension != "albedo-proxy" || got.BaseURL != "http://mac:4318" || got.Protocol != "responses" || got.AccountID == nil {
		t.Fatalf("saved %q as %+v", run.saved.Name, got)
	}
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["endpoint"] != "http://mac:4318" {
		t.Fatalf("saved keys %+v", keys)
	}
}

// An Anthropic API key rides the claude extension, which otherwise signs in:
// the row asks for the key, not an endpoint or a sign-in.
func TestLoginWizardAnthropicKeyRowAsksForTheKey(t *testing.T) {
	_, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "")
	run.startKeyRow("add-anthropic", "claude")
	run.answer(StepAPIKey, "sk-ant-fixture")
	run.manualModel("claude-fixture")
	if got := run.result(); run.saved.Name != "claude" || got.Extension != "claude" || got.BaseURL != "" || got.APIKey != "sk-ant-fixture" || got.Protocol != "chat_completions" {
		t.Fatalf("saved %q as %+v", run.saved.Name, got)
	}

	// Naming the saved key setup selects it as it stands rather than signing in.
	keyed := config.Settings{Extension: "claude", Model: "claude-fixture", Protocol: "chat_completions", HasKey: true}
	run = newWizardRun(t, conn, "claude", map[string]config.Settings{"claude": keyed})
	if got := run.result(); run.saved.Name != "claude" || got.Extension != "claude" || got.Model != "claude-fixture" {
		t.Fatalf("re-selecting saved %q as %+v", run.saved.Name, got)
	}
}

func TestLoginWizardGoogleAIStudioOffersDiscoveredModels(t *testing.T) {
	const native = "https://generativelanguage.googleapis.com/v1beta"
	fake, conn := newWizardDaemon(t, "gemini-discovered")
	run := newWizardRun(t, conn, "")
	run.startKeyRow("add-google-ai-studio", "studio")
	run.expect(StepBaseURL)
	if got := run.m.TextInput.Value(); got != native {
		t.Fatalf("the endpoint question offers %q, want the native endpoint", got)
	}
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.answer(StepAPIKey, "AIza-fixture")
	run.pick(StepModels, "model:gemini-discovered")
	if got := run.result(); got.Extension != "google-ai-studio" || got.BaseURL != native || got.Model != "gemini-discovered" || got.AccountID == nil || got.APIKey != "" {
		t.Fatalf("saved %+v", got)
	}
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["endpoint"] != native {
		t.Fatalf("the key was not saved at the native endpoint: %+v", keys)
	}
}

// A saved setup may leave its endpoint to the extension. A new key still
// needs a concrete endpoint, so editing its credential offers the native one
// and saves the key and the setup there.
func TestLoginWizardEditingAnEndpointlessSetupSavesTheKeyAtTheNativeEndpoint(t *testing.T) {
	const native = "https://generativelanguage.googleapis.com/v1beta"
	fake, conn := newWizardDaemon(t)
	run := newWizardRun(t, conn, "", map[string]config.Settings{"studio": {Extension: "google-ai-studio", Model: "gemini-fixture", Protocol: "chat_completions"}})
	run.m.advanced = true
	run.m.backToChoose()
	run.m.editCredential("studio")
	if run.m.Step == StepCredential {
		run.step(pickSelectMsg{ID: anotherAccount})
	}
	run.expect(StepBaseURL)
	if got := run.m.TextInput.Value(); got != native {
		t.Fatalf("editing offers endpoint %q, want the native one", got)
	}
	run.step(tea.KeyPressMsg{Code: tea.KeyEnter})
	run.answer(StepAPIKey, "AIza-edit")
	if keys := fake.savedKeys(); len(keys) != 1 || keys[0]["endpoint"] != native {
		t.Fatalf("the key was not saved at the native endpoint: %+v", keys)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if len(fake.patches) != 1 {
		t.Fatalf("saved the setup %d times", len(fake.patches))
	}
	profile, _ := fake.patches[0]["profiles"].(map[string]any)["studio"].(map[string]any)
	if profile["endpoint"] != native || profile["account_id"] != "saved-key" || profile["model"] != "gemini-fixture" {
		t.Fatalf("the edited setup was saved as %+v", profile)
	}
}

// agentPatch is the agent the wizard's last save sent for profile name.
func (d *wizardDaemon) agentPatch(t *testing.T, name string) map[string]any {
	t.Helper()
	d.mu.Lock()
	defer d.mu.Unlock()
	if len(d.patches) == 0 {
		t.Fatal("the wizard saved nothing")
	}
	profile, _ := d.patches[len(d.patches)-1]["profiles"].(map[string]any)[name].(map[string]any)
	agent, ok := profile["agent"].(map[string]any)
	if !ok {
		t.Fatalf("%s was saved without an agent: %+v", name, profile)
	}
	return agent
}

var saveForm = tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl}

// The agy row asks for no key, endpoint or model list: its form starts from
// agy's command, saving it has the daemon ask agy, and the model is picked
// from what agy answered once the person signed in.
func TestLoginWizardAgyRowSavesAnAgentProfile(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	fake.enquiries = [][]map[string]any{{
		enquiry("asking", ""), enquiry("signing_in", "FINISH-zq"),
		enquiry("answered", "", "gemini-4-neon", "Gemini 4 Neon", "gemini-4-hydrogen", "Gemini 4 Hydrogen"),
	}}
	run := newWizardRun(t, conn, "")
	run.pick(StepChoose, rowNewAgent+"add-agy")
	run.answer(StepName, "agy")
	run.expect(StepAgent)
	form := run.m.Agent
	if got := form.Inputs[agentCommand].Value(); got != "agy acp" || form.Flavor != config.AgentAntigravity {
		t.Fatalf("the form starts from command %q, flavor %q", got, form.Flavor)
	}
	if !slices.Equal(form.Fallbacks, []string{"work"}) {
		t.Fatalf("the form offers fallbacks %v", form.Fallbacks)
	}
	form.Inputs[agentEnv].SetValue("GEMINI_API_KEY=$GEMINI_KEY 'NOTE=two words'")
	form.Focus = slices.Index(agentFields, agentFallback)
	run.step(tea.KeyPressMsg{Code: tea.KeyRight})
	run.step(saveForm)
	if run.saved != nil {
		t.Fatalf("the profile was saved before its model was picked: %+v", run.saved)
	}
	if !slices.Equal(run.m.Catalog, []string{"gemini-4-neon", "gemini-4-hydrogen"}) || !strings.Contains(ansi.Strip(run.m.View()), "Gemini 4 Hydrogen") {
		t.Fatalf("the picker lists %v, not what the agent answered:\n%s", run.m.Catalog, ansi.Strip(run.m.View()))
	}
	asked := fake.asked[0]
	if asked["extension"] != "acp" || !reflect.DeepEqual(asked["agent"].(map[string]any)["command"], []any{"agy", "acp"}) {
		t.Fatalf("the daemon was asked about %+v", asked)
	}
	run.pick(StepModels, "model:gemini-4-hydrogen")

	got := run.result()
	want := &config.Agent{
		Command: []string{"agy", "acp"}, Flavor: config.AgentAntigravity, Fallback: "work",
		Env: map[string]*config.AgentValue{"GEMINI_API_KEY": {Value: "GEMINI_KEY", FromEnv: true}, "NOTE": {Value: "two words"}},
	}
	if run.saved.Name != "agy" || got.Extension != "acp" || got.Model != "gemini-4-hydrogen" || got.Protocol != "responses" || hasKey(got) || !reflect.DeepEqual(got.Agent, want) {
		t.Fatalf("saved %q as %+v with agent %+v", run.saved.Name, got, got.Agent)
	}
	sent := fake.agentPatch(t, "agy")
	if !reflect.DeepEqual(sent["command"], []any{"agy", "acp"}) || sent["flavor"] != "antigravity" || sent["fallback"] != "work" {
		t.Fatalf("the daemon was sent agent %+v", sent)
	}
	if env := sent["environment"].(map[string]any); !reflect.DeepEqual(env["GEMINI_API_KEY"], map[string]any{"source": "env", "value": "GEMINI_KEY"}) ||
		!reflect.DeepEqual(env["NOTE"], map[string]any{"source": "literal", "value": "two words"}) {
		t.Fatalf("the daemon was sent environment %+v", env)
	}
}

// Every agent the daemon knows has a row that fills in its command and saves
// the flavor the daemon starts it by. A wrong flavor would start the agent
// with its own prompt and tools.
func TestLoginWizardKnownAgentRowsSaveTheirCommandAndFlavor(t *testing.T) {
	for _, known := range []struct {
		row, name, flavor string
		command           []string
	}{
		{"add-agy", "agy", config.AgentAntigravity, []string{"agy", "acp"}},
		{"add-omp", "omp", config.AgentOhMyPi, []string{"omp", "acp"}},
	} {
		t.Run(known.name, func(t *testing.T) {
			fake, conn := newWizardDaemon(t)
			fake.enquiries = [][]map[string]any{{enquiry("answered", "", "model-zq", "Model ZQ")}}
			run := newWizardRun(t, conn, "")
			run.pick(StepChoose, rowNewAgent+known.row)
			// A blank answer takes the name the row suggests.
			run.answer(StepName, "")
			run.expect(StepAgent)
			run.step(saveForm)
			run.pick(StepModels, "model:model-zq")
			got := run.result()
			if run.saved.Name != known.name || !reflect.DeepEqual(got.Agent, &config.Agent{Command: known.command, Flavor: known.flavor}) {
				t.Fatalf("saved %q with agent %+v", run.saved.Name, got.Agent)
			}
			if sent := fake.agentPatch(t, known.name); sent["flavor"] != known.flavor {
				t.Fatalf("the daemon was sent agent %+v", sent)
			}
		})
	}
}

// The form's agent field reaches every kind in both directions, and shows
// the chosen one even where the whole choice does not fit.
func TestAgentFormKindStepsThroughEveryAgent(t *testing.T) {
	form := newAgentForm("helper", false, config.Agent{}, nil)
	form.Focus = slices.Index(agentFields, agentKind)
	for _, step := range []struct {
		key           rune
		flavor, shown string
	}{
		{tea.KeyRight, config.AgentAntigravity, "‹Antigravity›"},
		{tea.KeyRight, config.AgentOhMyPi, "‹omp›"},
		{tea.KeyRight, "", "‹other›"},
		{tea.KeyLeft, config.AgentOhMyPi, "‹omp›"},
	} {
		form.update(tea.KeyPressMsg{Code: step.key})
		if form.Flavor != step.flavor {
			t.Fatalf("the form moved to %q, want %q", form.Flavor, step.flavor)
		}
		for _, width := range []int{100, 36} {
			if drawn := ansi.Strip(strings.Join(form.view(width, nil), "\n")); !strings.Contains(drawn, step.shown) {
				t.Fatalf("at width %d the form does not show %s:\n%s", width, step.shown, drawn)
			}
		}
	}
}

// The accounts list calls a known agent's setup by the agent's name, and
// offers to add only the known agents that have no setup yet.
func TestAccountsOffersKnownAgentsWithoutASetup(t *testing.T) {
	_, conn := newWizardDaemon(t)
	agent := func(flavor string, command ...string) config.Settings {
		return config.Settings{Extension: "acp", Model: "m", Protocol: "responses", Agent: &config.Agent{Command: command, Flavor: flavor}}
	}
	run := newWizardRun(t, conn, "", map[string]config.Settings{
		"agy": agent(config.AgentAntigravity, "agy", "acp"), "second": agent(config.AgentAntigravity, "agy", "acp"),
	})
	rows, more := run.m.agentRows(map[string]func(int) string{})
	var names []string
	for _, row := range rows {
		names = append(names, row.Name)
	}
	if want := []string{"Antigravity", "second", "add omp", "add another ACP agent"}; !slices.Equal(names, want) || more != nil {
		t.Fatalf("the list shows %q, want %q", names, want)
	}
}

// Any other agent is asked the same way once its command is given. A form
// without a command stays open and says why, and so does one whose agent
// could not be asked, with the daemon's reason.
func TestLoginWizardAgentRowAsksForACommandAndAModel(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	fake.enquiries = [][]map[string]any{
		{enquiry("failed", "NOT-FOUND-zq")},
		{enquiry("answered", "", "helper-large", "helper-large")},
		{enquiry("answered", "")},
	}
	run := newWizardRun(t, conn, "")
	run.pick(StepChoose, rowNewAgent+otherAgentRow)
	// A profile of another provider is not turned into an agent's.
	run.answer(StepName, "work")
	run.expect(StepName)
	if run.m.Error == "" {
		t.Fatal("naming a profile of another provider was accepted")
	}
	run.answer(StepName, "helper")
	run.expect(StepAgent)
	run.step(saveForm)
	run.expect(StepAgent)
	if run.m.Error == "" || run.saved != nil || len(fake.asked) != 0 {
		t.Fatalf("a form without a command saved, asked or said nothing: %q", run.m.Error)
	}
	run.m.Agent.Inputs[agentCommand].SetValue("/opt/missing --acp")
	run.step(saveForm)
	run.expect(StepAgent)
	if run.saved != nil || !strings.Contains(ansi.Strip(run.m.View()), "NOT-FOUND-zq") {
		t.Fatalf("an agent that could not be asked saved or did not say why:\n%s", ansi.Strip(run.m.View()))
	}
	run.m.Agent.Inputs[agentCommand].SetValue(`/opt/helper --acp "a b"`)
	run.step(saveForm)
	run.pick(StepModels, "model:helper-large")
	got := run.result()
	want := &config.Agent{Command: []string{"/opt/helper", "--acp", "a b"}}
	if got.Extension != "acp" || got.Model != "helper-large" || !reflect.DeepEqual(got.Agent, want) {
		t.Fatalf("saved %+v with agent %+v", got, got.Agent)
	}

	// An agent with no model setting answers with no models: its model is typed.
	run = newWizardRun(t, conn, "")
	run.pick(StepChoose, rowNewAgent+otherAgentRow)
	run.answer(StepName, "plain")
	run.m.Agent.Inputs[agentCommand].SetValue("/opt/plain")
	run.step(saveForm)
	run.manualModel("plain-model")
	if got := run.result(); run.saved.Name != "plain" || got.Model != "plain-model" {
		t.Fatalf("saved %q as %+v", run.saved.Name, got)
	}
}

// While the agent waits for a sign-in the screen says what the daemon says,
// and esc goes back to the form and gives the enquiry up. An answer that
// arrives afterwards changes nothing.
func TestLoginWizardLeavingGivesAnAgentEnquiryUp(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	fake.enquiries = [][]map[string]any{{enquiry("signing_in", "FINISH-zq")}}
	run := newWizardRun(t, conn, "")
	run.pick(StepChoose, rowNewAgent+"add-agy")
	run.answer(StepName, "agy")
	var begin tea.Cmd
	run.m, begin = run.m.Update(saveForm)
	answer := begin()
	run.m, _ = run.m.Update(answer)
	if run.m.Step != StepModels || !strings.Contains(ansi.Strip(run.m.View()), "FINISH-zq") {
		t.Fatalf("a waiting sign-in is not shown:\n%s", ansi.Strip(run.m.View()))
	}
	run.step(tea.KeyPressMsg{Code: tea.KeyEscape})
	if run.m.Step != StepAgent || !slices.Equal(fake.cancelled, []string{"agy"}) {
		t.Fatalf("esc left step %v and cancelled %v", run.m.Step, fake.cancelled)
	}
	late := answer.(agentEnquiryMsg)
	late.Enquiry = daemon.AgentEnquiry{State: "answered", Models: []daemon.AgentModel{{ID: "m", Name: "m"}}}
	run.m, _ = run.m.Update(late)
	if run.m.Step != StepAgent {
		t.Fatalf("a late answer moved the form to step %v", run.m.Step)
	}
}

// Editing an agent setup opens its form on what is saved and saves the
// change without asking for a model. A variable the form no longer names is
// removed.
func TestLoginWizardEditingAnAgentSetupSavesItsForm(t *testing.T) {
	fake, conn := newWizardDaemon(t)
	saved := config.Settings{Extension: "acp", Model: "gemini-4-neon", Protocol: "responses", Agent: &config.Agent{
		Command: []string{"agy", "acp"}, Flavor: config.AgentAntigravity, Fallback: "work", Mode: "plan", Models: []string{"gemini-4-neon"},
		Env: map[string]*config.AgentValue{"KEY": {Value: "AGY_KEY", FromEnv: true}, "OLD": {Value: "1"}},
	}}
	run := newWizardRun(t, conn, "", map[string]config.Settings{"agy": saved})
	run.m.advanced = true
	run.m.backToChoose()
	run.m.editCredential("agy")
	run.expect(StepAgent)
	form := run.m.Agent
	if got := form.Inputs[agentEnv].Value(); got != "KEY=$AGY_KEY OLD=1" || form.Fallback != "work" || !form.Editing {
		t.Fatalf("the form opened on environment %q, fallback %q", got, form.Fallback)
	}
	form.Inputs[agentEnv].SetValue("KEY=$AGY_KEY")
	form.Focus = slices.Index(agentFields, agentKind)
	run.step(tea.KeyPressMsg{Code: tea.KeyLeft})
	run.step(saveForm)
	sent := fake.agentPatch(t, "agy")
	env := sent["environment"].(map[string]any)
	if old, present := env["OLD"]; !present || old != nil || env["KEY"] == nil {
		t.Fatalf("the dropped variable was not removed: %+v", env)
	}
	// No field edits what was written by hand, and saving keeps it.
	if sent["mode"] != "plan" || !reflect.DeepEqual(sent["models"], []any{"gemini-4-neon"}) {
		t.Fatalf("saving the form changed the hand-written mode or models: %+v", sent)
	}
	if sent["flavor"] != nil || sent["fallback"] != "work" || !reflect.DeepEqual(sent["models"], []any{"gemini-4-neon"}) {
		t.Fatalf("the edit was saved as %+v", sent)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if profile := fake.patches[len(fake.patches)-1]["profiles"].(map[string]any)["agy"].(map[string]any); profile["model"] != "gemini-4-neon" || fake.patches[len(fake.patches)-1]["default_profile"] != nil {
		t.Fatalf("the edit changed the model or the default: %+v", fake.patches[len(fake.patches)-1])
	}
}
