// Package webhooks manages signed webhooks for sessions.
package webhooks

import (
	"cmp"
	"context"
	"errors"
	"slices"

	"albedo/cli/internal/terminalclient"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

// Model is the Webhooks screen: every signed endpoint grouped by
// the session it wakes, their inboxes, and whether the agent of the session it
// was opened from may manage its own. Changes use the typed webhook API and
// reload the list after saving.
type Model struct {
	widgets.ListView
	screenstate.PageStatus

	Conn *daemon.Connection
	Form *webhookForm
	// Reveal holds a generated secret until it is dismissed; it is never
	// fetched again.
	Reveal         *webhookSecret
	SessionID      string
	PermissionETag string
	confirm        chrome.Confirm
	// Sessions are the ones a hook can target, the current one first.
	Sessions        []daemon.Session
	Hooks           []webhookEntry
	AgentManagement bool
	// Mounted reports whether the extension is on globally; the daemon only
	// listens for deliveries then.
	Mounted bool
	Loaded  bool
}

type webhookEntry struct {
	ETag     string
	ID       string
	Session  string
	Name     string
	Address  string
	URL      string
	Header   string
	Prefix   string
	Deferred string
	Queued   int
	Enabled  bool
}

type webhookSecret struct{ Hook, Session, Secret string }

type webhooksLoadedMsg struct {
	PermissionETag string
	Err            error
	Sessions       []daemon.Session
	Hooks          []webhookEntry
	Gen            int
	Agent          bool
	Mounted        bool
}

type webhooksSavedMsg struct {
	Err    error
	Reveal *webhookSecret
	Notice string
	Gen    int
}

type (
	DoneMsg struct{}
	OpenMsg struct{}
)

const (
	defaultSignatureHeader = "x-albedo-signature"
	defaultSignaturePrefix = "sha256="
)

func New(conn *daemon.Connection, sessionID string) Model {
	return Model{
		Conn:       conn,
		SessionID:  sessionID,
		Mounted:    true,
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("find a webhook"),
	}
}

func (m *Model) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

// Confirming reports a question waiting for enter or esc.
func (m *Model) Confirming() bool { return m.confirm.Asking() }

func (m *Model) Init() tea.Cmd { return m.loadCmd(m.Generation) }

func (m *Model) loadCmd(gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return webhooksLoadedMsg{Gen: gen, Err: errors.New("daemon connection unavailable")}
		}
		ctx := context.Background()
		mounted, err := checkWebhooksExtension(ctx, conn, sessionID)
		if err != nil {
			return webhooksLoadedMsg{Gen: gen, Err: err}
		}
		sessions, err := fetchWebhookSessions(ctx, conn, sessionID)
		if err != nil {
			return webhooksLoadedMsg{Gen: gen, Err: err}
		}
		rows, err := daemon.ListWebhooks(ctx, conn, "")
		if err != nil {
			return webhooksLoadedMsg{Gen: gen, Err: err}
		}
		allowed, etag, err := daemon.GetWebhookPermission(ctx, conn, sessionID)
		if err != nil {
			return webhooksLoadedMsg{Gen: gen, Err: err}
		}
		hooks := buildWebhookEntries(rows, sessions)
		return webhooksLoadedMsg{Sessions: sessions, Hooks: hooks, Agent: allowed, Mounted: mounted, PermissionETag: etag, Gen: gen}
	}
}

func checkWebhooksExtension(ctx context.Context, conn *daemon.Connection, sessionID string) (bool, error) {
	extensions, err := daemon.ListExtensions(ctx, conn, sessionID)
	if err != nil {
		return false, err
	}
	i := slices.IndexFunc(extensions, func(ext daemon.ExtensionSummary) bool { return ext.Name == "webhooks" })
	if i < 0 {
		return true, nil
	}
	if !extensions[i].Enabled {
		return false, errors.New("webhooks are off for this session; turn them on in /extensions")
	}
	return extensions[i].GlobalEnabled, nil
}

func fetchWebhookSessions(ctx context.Context, conn *daemon.Connection, currentSession string) ([]daemon.Session, error) {
	all, err := daemon.ListAllSessions(ctx, conn)
	if err != nil {
		return nil, err
	}
	sessions := make([]daemon.Session, 0, len(all))
	for _, item := range all {
		if item.ID == currentSession {
			sessions = slices.Insert(sessions, 0, item)
		} else {
			sessions = append(sessions, item)
		}
	}
	return sessions, nil
}

func buildWebhookEntries(rows []protocol.Hook, sessions []daemon.Session) []webhookEntry {
	hooks := make([]webhookEntry, len(rows))
	for i, row := range rows {
		hook := row.ConfigurationResource.Value
		hooks[i] = webhookEntry{
			ETag: row.ConfigurationResource.ETag, ID: hook.ID, Session: hook.SessionID, Name: hook.Name,
			Header: hook.SignatureHeader, Prefix: hook.SignaturePrefix, Enabled: hook.Enabled, Queued: int(row.PendingCount),
		}
		if row.DeliveryURL != nil {
			hooks[i].URL, hooks[i].Address = *row.DeliveryURL, *row.DeliveryURL
		}
		if row.DeferralReason != nil {
			hooks[i].Deferred = row.DeferralReason.Detail
		}
	}
	// Group by session in the order they are offered, current first.
	rank := func(id string) int {
		if i := slices.IndexFunc(sessions, func(s daemon.Session) bool { return s.ID == id }); i >= 0 {
			return i
		}
		return len(sessions)
	}
	slices.SortStableFunc(hooks, func(a, b webhookEntry) int { return cmp.Compare(rank(a.Session), rank(b.Session)) })
	return hooks
}

// save runs steps in order and stops at the first failure; a generated secret
// from any step is carried back to be shown once.
func (m *Model) save(gen int, notice string, steps ...daemon.WebhookRequest) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		msg := runWebhookSteps(context.Background(), conn, sessionID, notice, steps)
		msg.Gen = gen
		return msg
	}
}

func runWebhookSteps(ctx context.Context, conn *daemon.Connection, sessionID, notice string, steps []daemon.WebhookRequest) webhooksSavedMsg {
	var reveal *webhookSecret
	created, etag := "", ""
	for _, step := range steps {
		if step.HookID == "" {
			step.HookID = created
		}
		if etag != "" && step.HookID == created {
			step.ETag = etag
		}
		res, err := runWebhookStep(ctx, conn, sessionID, step)
		if err != nil {
			// The hook exists with this secret even though a later step
			// failed, so it still has to be shown.
			return webhooksSavedMsg{Reveal: reveal, Err: err}
		}
		if res.Message != "" {
			notice = res.Message
		}
		if res.Hook == nil {
			continue
		}
		created, etag = res.Hook.Value.ID, res.Hook.ETag
		if res.Secret != "" {
			reveal = &webhookSecret{Hook: res.Hook.Value.Name, Session: res.Hook.Value.SessionID, Secret: res.Secret}
		}
	}
	return webhooksSavedMsg{Notice: notice, Reveal: reveal}
}

func runWebhookStep(ctx context.Context, conn *daemon.Connection, sessionID string, step daemon.WebhookRequest) (*daemon.WebhookResult, error) {
	switch step.Action {
	case daemon.WebhookCreate:
		return daemon.CreateWebhook(ctx, conn, daemon.WebhookCreateRequest{
			SessionID:       step.SessionID,
			Name:            step.Name,
			Secret:          optionalWebhookText(step.Secret),
			SignatureHeader: optionalWebhookText(step.Header),
			SignaturePrefix: &step.Prefix,
		})
	case daemon.WebhookSignature:
		return daemon.EditWebhook(ctx, conn, step.HookID, step.ETag, daemon.WebhookPatch{
			SignatureHeader: protocol.SetPatch(step.Header),
			SignaturePrefix: protocol.SetPatch(step.Prefix),
		})
	case daemon.WebhookRotate:
		return daemon.RotateWebhookSecret(ctx, conn, step.HookID, step.ETag, step.Secret)
	case daemon.WebhookEnable, daemon.WebhookDisable:
		enabled := step.Action == daemon.WebhookEnable
		return daemon.EditWebhook(ctx, conn, step.HookID, step.ETag, daemon.WebhookPatch{Enabled: protocol.SetPatch(enabled)})
	case daemon.WebhookDelete:
		return daemon.DeleteWebhook(ctx, conn, step.HookID, step.ETag)
	case daemon.WebhookAgentEnable, daemon.WebhookAgentDisable:
		return daemon.SetWebhookPermission(ctx, conn, sessionID, step.ETag, step.Action == daemon.WebhookAgentEnable)
	default:
		return nil, errors.New("unknown webhook form action")
	}
}

// setHooks lists the hooks under the sessions they wake, keeping the cursor
// on the hook it was on.
func (m *Model) setHooks(hooks []webhookEntry) {
	m.Hooks = hooks
	rows := make([]widgets.ListRow, len(hooks))
	for i, hook := range hooks {
		rows[i] = m.entry(hook)
	}
	m.SetRows(rows)
}

// hook is the listed hook with this ID.
func (m *Model) hook(id string) (webhookEntry, bool) {
	i := slices.IndexFunc(m.Hooks, func(h webhookEntry) bool { return h.ID == id })
	if i < 0 {
		return webhookEntry{}, false
	}
	return m.Hooks[i], true
}

// current is the hook under the cursor.
func (m *Model) current() (webhookEntry, bool) {
	row, ok := m.HighlightedListRow()
	if !ok {
		return webhookEntry{}, false
	}
	return m.hook(row.Key)
}

func (m *Model) begin(notice string, steps ...daemon.WebhookRequest) (Model, tea.Cmd) {
	for i := range steps {
		if steps[i].Action == daemon.WebhookAgentEnable || steps[i].Action == daemon.WebhookAgentDisable {
			steps[i].ETag = m.PermissionETag
		} else if hook, ok := m.hook(steps[i].HookID); ok {
			steps[i].ETag = hook.ETag
		}
	}
	m.Error, m.Notice = "", ""
	m.Saving = true
	m.Generation = screenstate.NextGeneration()
	return *m, m.save(m.Generation, notice, steps...)
}

func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case webhooksLoadedMsg:
		if !m.Settle(msg.Gen, msg.Err, &m.Loading) {
			return *m, nil
		}
		m.Loaded = true
		m.PermissionETag = msg.PermissionETag
		m.Sessions, m.AgentManagement, m.Mounted = msg.Sessions, msg.Agent, msg.Mounted
		m.setHooks(msg.Hooks)
		return *m, nil
	case webhooksSavedMsg:
		if msg.Gen != m.Generation {
			return *m, nil
		}
		m.Saving, m.Reveal = false, msg.Reveal
		if msg.Err != nil {
			m.Error = msg.Err.Error()
			if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](msg.Err); uncertain {
				return *m, nil
			}
			if msg.Reveal == nil {
				return *m, nil
			}
		} else {
			m.Form, m.Notice = nil, msg.Notice
		}
		m.Loading, m.Generation = true, screenstate.NextGeneration()
		return *m, m.loadCmd(m.Generation)
	case tea.KeyPressMsg:
		return m.handleKey(msg)
	case tea.PasteMsg:
		if m.Saving || m.Reveal != nil || m.Form == nil {
			return *m, nil
		}
		_, cmd := m.Form.update(msg)
		return *m, cmd
	}
	return *m, nil
}

// handleKey routes a key to the open part of the screen: the secret, the
// form, the question, or the list.
func (m *Model) handleKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	key := msg.String()
	switch {
	case m.Reveal != nil:
		return m.revealKey(key)
	case m.Form != nil:
		return m.formKey(msg)
	case m.confirm.Asking():
		return m.confirmKey(msg)
	case key == "esc" || key == "ctrl+c":
		return *m, func() tea.Msg { return DoneMsg{} }
	case m.Saving || m.Loading:
		return *m, nil
	}
	return m.browseKey(msg)
}

func (m *Model) revealKey(key string) (Model, tea.Cmd) {
	switch key {
	case "ctrl+l":
		m.Error, m.Notice = "", "Secret copied."
		return *m, terminalclient.CopyText(m.Reveal.Secret)
	case "enter", "esc":
		m.Reveal = nil
	}
	return *m, nil
}

func (m *Model) formKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if msg.String() == "esc" {
		m.Form, m.Error = nil, ""
		return *m, nil
	}
	if m.Saving {
		return *m, nil
	}
	submit, cmd := m.Form.update(msg)
	if !submit {
		return *m, cmd
	}
	steps, notice, err := m.Form.steps()
	if err != nil {
		m.Error = err.Error()
		return *m, nil
	}
	if len(steps) == 0 {
		m.Form = nil
		m.Error, m.Notice = "", "No changes made."
		return *m, nil
	}
	return m.begin(notice, steps...)
}

// confirmKey runs the change a question asked about on enter; esc cancels and
// every other key is ignored.
func (m *Model) confirmKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if !m.confirm.Key(msg) {
		return *m, nil
	}
	what, id := m.confirm.What, m.confirm.Target
	m.confirm.Dismiss()
	hook, ok := m.hook(id)
	if !ok {
		return *m, nil
	}
	action := daemon.WebhookAction(what)
	note := "New secret for " + hook.Name
	switch action {
	case daemon.WebhookEnable:
		note = hook.Name + " enabled."
	case daemon.WebhookDisable:
		note = hook.Name + " disabled. New deliveries will receive a 404 response."
	case daemon.WebhookDelete:
		note = "Deleted " + hook.Name
	case daemon.WebhookCreate, daemon.WebhookSignature, daemon.WebhookRotate, daemon.WebhookAgentEnable, daemon.WebhookAgentDisable:
	}
	return m.begin(note, daemon.WebhookRequest{Action: action, HookID: hook.ID})
}

func (m *Model) browseKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	key := msg.String()
	if key == "ctrl+r" {
		m.Error, m.Notice = "", ""
		m.Loading = true
		m.Generation = screenstate.NextGeneration()
		return *m, m.loadCmd(m.Generation)
	}
	if !m.Loaded {
		return *m, nil
	}
	switch key {
	case "ctrl+o":
		m.Error, m.Notice = "", ""
		m.Form = newWebhookForm(nil, m.Sessions, m.SessionID)
	case "ctrl+t":
		return m.toggleAgent()
	case "enter", "ctrl+e", "ctrl+d", "ctrl+x", "ctrl+g", "ctrl+l":
		if hook, selected := m.current(); selected {
			return m.selectedHookKey(key, hook)
		}
	default:
		cmd := m.UpdateList(msg)
		return *m, cmd
	}
	return *m, nil
}

func (m *Model) selectedHookKey(key string, hook webhookEntry) (Model, tea.Cmd) {
	switch key {
	case "enter":
		return m.toggleHook(hook)
	case "ctrl+e":
		m.Error, m.Notice = "", ""
		m.Form = newWebhookForm(&hook, m.Sessions, m.SessionID)
	case "ctrl+d", "ctrl+x":
		m.askHook(daemon.WebhookDelete, hook, "delete", "Its URL will stop working. Accepted deliveries stay in the inbox. Delete "+hook.Name+"?")
	case "ctrl+g":
		m.askHook(daemon.WebhookRotate, hook, "new secret", "The sender must use the new secret. Replace the secret for "+hook.Name+"?")
	case "ctrl+l":
		return m.copyHookURL(hook)
	}
	return *m, nil
}

func (m *Model) copyHookURL(hook webhookEntry) (Model, tea.Cmd) {
	address := cmp.Or(hook.Address, hook.URL)
	if address == "" {
		m.Error, m.Notice = "No URL to copy: webhooks stopped listening.", ""
		return *m, nil
	}
	m.Error, m.Notice = "", "URL copied."
	return *m, terminalclient.CopyText(address)
}

// toggleHook switches a hook on or off now; an off hook answers new deliveries
// with a 404, so the notice says so.
func (m *Model) toggleHook(hook webhookEntry) (Model, tea.Cmd) {
	action, note := daemon.WebhookEnable, hook.Name+" enabled."
	if hook.Enabled {
		action, note = daemon.WebhookDisable, hook.Name+" disabled. New deliveries will receive a 404 response."
	}
	return m.begin(note, daemon.WebhookRequest{Action: action, HookID: hook.ID})
}

func (m *Model) toggleAgent() (Model, tea.Cmd) {
	action, note := daemon.WebhookAgentEnable, "This session's agent can now manage its own webhooks."
	if m.AgentManagement {
		action, note = daemon.WebhookAgentDisable, "This session's agent can no longer manage its webhooks."
	}
	return m.begin(note, daemon.WebhookRequest{Action: action})
}

func (m *Model) askHook(action daemon.WebhookAction, hook webhookEntry, verb, prompt string) {
	m.Error = ""
	m.confirm.Ask(string(action), hook.ID, verb, prompt)
}

func optionalWebhookText(text string) *string {
	if text == "" {
		return nil
	}
	return &text
}
