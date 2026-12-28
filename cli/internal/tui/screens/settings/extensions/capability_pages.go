package extensions

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"

	"albedo/cli/internal/tui/screens/settings/forms"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// CapabilityPage lists one kind of agent context: skills, instruction
// files, or MCP servers. Enter changes the global default and shift+enter
// changes this session only. MCP servers are added and edited through one
// form (mcp_form.go) that opens over the list.
type CapabilityPage struct {
	widgets.ListView
	screenstate.PageStatus

	Prefs            config.CapabilityPrefs
	Conn             *daemon.Connection
	Form             *mcpForm
	SignIn           *mcpSignIn
	openBrowser      func(string)
	Revision         string
	Kind             string
	SessionID        string
	SessionETag      string
	GlobalETag       string
	MCPETag          string
	confirm          chrome.Confirm
	Items            []capabilityItem
	Diagnostics      []string
	ExtensionEnabled bool
	// noticeWarns says the notice is a warning rather than a save that went through.
	noticeWarns bool
}

type capabilityItem struct {
	ID, Title, Detail string
	Candidate         daemon.CatalogCandidate
	Secrets           daemon.MCPSecretNames
	Server            config.MCPServer
	// Editor is the server an ACP session's editor supplied, nil for a
	// configured server or a catalog row.
	Editor *protocol.ACPMCPServerState
}
type capabilityLoadedMsg struct {
	SessionETag, GlobalETag, MCPETag string
	Prefs                            config.CapabilityPrefs
	Revision                         string
	Diagnostics                      []string
	Err                              error
	Items                            []capabilityItem
	Gen                              int
	ExtensionEnabled                 bool
}
type capabilitySavedMsg struct {
	Err    error
	Notice string
	Warns  bool
	Gen    int
}
type (
	CapabilityPageDoneMsg    struct{}
	CapabilityPageChangedMsg struct{}
)

type OpenCapabilityMsg struct{ Kind string }

// The confirmations that are not a scope change; the scopes are the other
// confirm.what values.
const (
	actionEnableExtension = "extension"
	actionDeleteServer    = "delete"
)

// capabilityNouns names what each page lists, singular; counted pluralizes it.
var capabilityNouns = map[string]string{"skills": "skill", "instructions": "instruction file", "mcp": "MCP server"}

var (
	mcpHeaderName = regexp.MustCompile(`^[!#$%&'*+.^_` + "`" + `|~0-9A-Za-z-]+$`)
	mcpName       = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`)
)

func NewCapabilityPage(conn *daemon.Connection, sessionID, kind string) CapabilityPage {
	noun := capabilityNouns[kind]
	return CapabilityPage{
		Conn: conn, SessionID: sessionID, Kind: kind,
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("search " + noun + "s"),
	}
}

func NewCapabilityPageWithBrowser(conn *daemon.Connection, sessionID, kind string, browser func(string)) CapabilityPage {
	m := NewCapabilityPage(conn, sessionID, kind)
	m.openBrowser = browser
	return m
}

func (m *CapabilityPage) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

// Confirming reports a question waiting for enter or esc.
func (m *CapabilityPage) Confirming() bool { return m.confirm.Asking() }

func (m *CapabilityPage) Init() tea.Cmd { return m.loadCmd(m.Generation) }

func (m *CapabilityPage) loadCmd(gen int) tea.Cmd {
	conn, sessionID, kind := m.Conn, m.SessionID, m.Kind
	return func() tea.Msg {
		catalog, err := daemon.GetCapabilityCatalog(context.Background(), conn, sessionID)
		if err != nil {
			return capabilityLoadedMsg{Gen: gen, Err: err}
		}
		settings, err := daemon.GetSettings(context.Background(), conn)
		if err != nil {
			return capabilityLoadedMsg{Gen: gen, Err: err}
		}
		configuration, err := daemon.GetSessionConfiguration(context.Background(), conn, sessionID)
		if err != nil {
			return capabilityLoadedMsg{Gen: gen, Err: err}
		}
		items, err := capabilityItemsForKind(kind, catalog, settings)
		if err != nil {
			return capabilityLoadedMsg{Gen: gen, Err: err}
		}
		if kind == "mcp" {
			session, err := daemon.GetSession(context.Background(), conn, sessionID)
			if err != nil {
				return capabilityLoadedMsg{Gen: gen, Err: err}
			}
			items = append(items, editorItems(session.EditorMCPServers())...)
		}
		return capabilityLoadedMsg{
			Items:            items,
			Revision:         catalog.Revision,
			Diagnostics:      catalog.Diagnostics,
			Prefs:            settings.Capabilities,
			ExtensionEnabled: catalog.Extensions[kind],
			SessionETag:      configuration.ETag,
			GlobalETag:       settings.ETags["capabilities"],
			MCPETag:          settings.ETags["mcp"],
			Gen:              gen,
		}
	}
}

func capabilityItemsForKind(kind string, catalog daemon.CapabilityCatalog, settings daemon.Settings) ([]capabilityItem, error) {
	var items []capabilityItem
	switch kind {
	case "mcp":
		items = mcpCatalogItems(settings, catalog.Candidates)
	case "skills", "instructions":
		items = catalogCapabilityItems(kind, catalog.Candidates)
	default:
		return nil, errors.New("unknown capability page")
	}
	slices.SortFunc(items, func(a, b capabilityItem) int { return strings.Compare(a.ID, b.ID) })
	return items, nil
}

func mcpCatalogItems(settings daemon.Settings, candidates []daemon.CatalogCandidate) []capabilityItem {
	items := mcpItems(settings)
	byPrefKey := make(map[string]daemon.CatalogCandidate, len(candidates))
	for _, candidate := range candidates {
		if candidate.Kind == "mcp" && candidate.PreferenceKey != nil {
			byPrefKey[*candidate.PreferenceKey] = candidate
		}
	}
	for i := range items {
		if candidate, ok := byPrefKey["mcp:"+items[i].ID]; ok {
			items[i].Candidate = candidate
		}
	}
	return items
}

func catalogCapabilityItems(kind string, candidates []daemon.CatalogCandidate) []capabilityItem {
	items := []capabilityItem{}
	for _, candidate := range candidates {
		if candidate.Kind == kind {
			items = append(items, capabilityItem{ID: candidate.ID, Title: candidate.Title, Detail: candidate.Source, Candidate: candidate})
		}
	}
	return items
}

// mcpItems lists the configured servers with the names of the secrets the
// daemon holds for them (never their contents).
func mcpItems(settings daemon.Settings) []capabilityItem {
	items := make([]capabilityItem, 0, len(settings.MCP))
	for name, server := range settings.MCP {
		address := server.URL
		switch server.Type {
		case "stdio":
			address = server.Command
		case "socket":
			address = server.Socket
		}
		items = append(items, capabilityItem{ID: name, Title: name, Detail: server.Type + " · " + address, Server: server, Secrets: settings.Credentials.MCP[name]})
	}
	return items
}

func (m *CapabilityPage) enableExtensionCmd(gen int) tea.Cmd {
	conn, sessionID, kind, sessionETag := m.Conn, m.SessionID, m.Kind, m.SessionETag
	return func() tea.Msg {
		_, err := daemon.SelectExtension(context.Background(), conn, sessionID, daemon.CapabilitySelectionRequest{Name: kind, Scope: scopeSession, ETag: sessionETag, Enabled: new(true)})
		if err != nil {
			return capabilitySavedMsg{Gen: gen, Err: err}
		}
		reloaded, reloadErr := daemon.ReloadSession(context.Background(), conn, sessionID, daemon.ReloadRequest{Target: new("session")})
		warning, warns := reloaded.Message(), true
		switch {
		case reloadErr != nil:
			warning = "Extension enabled. Reload failed: " + reloadErr.Error()
			if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](reloadErr); uncertain {
				warning = "Extension enabled. Reload unconfirmed: " + reloadErr.Error()
			}
		case reloaded.Session == nil:
			warning = "Extension enabled. Reload unconfirmed."
		case reloaded.Session.State != "applied":
			warning = "Extension enabled. Session reload " + reloaded.Session.State + ". " + reloaded.Message()
		default:
			warns = false
		}
		return capabilitySavedMsg{Gen: gen, Notice: warning, Warns: warns}
	}
}

// choiceCmd sends one selection in a scope: enabled sets it, nil drops this
// session's own choice.
func (m *CapabilityPage) choiceCmd(item capabilityItem, scope string, enabled *bool, gen int) tea.Cmd {
	etag := m.SessionETag
	if scope == scopeGlobal {
		etag = m.GlobalETag
	}
	conn, sessionID, kind, revision, name := m.Conn, m.SessionID, m.Kind, m.Revision, capabilityChoiceID(item, scope)
	return func() tea.Msg {
		result, err := daemon.SetCapability(context.Background(), conn, sessionID, daemon.CapabilitySelectionRequest{Kind: kind, Name: name, Revision: revision, ETag: etag, Scope: scope, Enabled: enabled})
		return capabilitySavedMsg{Gen: gen, Err: err, Notice: strings.TrimSpace(result.Message + " " + result.Warning), Warns: result.Warning != ""}
	}
}

// saveMCPCmd saves the definition and secrets together under the observed group validator.
func (m *CapabilityPage) saveMCPCmd(sub mcpSubmission, gen int) tea.Cmd {
	conn, sessionID, mcpETag, stored := m.Conn, m.SessionID, m.MCPETag, m.storedSecrets(sub.Name)
	return func() tea.Msg {
		result, err := daemon.SaveMCP(context.Background(), conn, sessionID, daemon.MCPUpdateRequest{Name: sub.Name, ETag: mcpETag, StoredSecrets: stored, Server: &sub.Server, Secrets: sub.Secrets})
		return capabilitySavedMsg{Gen: gen, Err: err, Notice: strings.TrimSpace(result.Message + " " + result.Warning), Warns: result.Warning != ""}
	}
}

func (m *CapabilityPage) deleteMCPCmd(name string, gen int) tea.Cmd {
	conn, sessionID, mcpETag := m.Conn, m.SessionID, m.MCPETag
	return func() tea.Msg {
		result, err := daemon.SaveMCP(context.Background(), conn, sessionID, daemon.MCPUpdateRequest{Name: name, ETag: mcpETag})
		return capabilitySavedMsg{Gen: gen, Err: err, Notice: strings.TrimSpace(result.Message + " " + result.Warning), Warns: result.Warning != ""}
	}
}

// openForm starts adding a server, or editing the highlighted one with its
// stored credentials summarized (never shown).
func (m *CapabilityPage) openForm(edit bool) {
	m.Error, m.Notice = "", ""
	if !edit {
		m.Form = newMCPForm("", config.MCPServer{Type: "http"}, daemon.MCPSecretNames{})
		return
	}
	item, ok := m.current()
	if !ok {
		return
	}
	m.Form = newMCPForm(item.ID, item.Server, item.Secrets)
}

// save starts the request cmd builds under a fresh generation, so its reply
// is the only one that settles the save.
func (m *CapabilityPage) save(cmd func(int) tea.Cmd) (CapabilityPage, tea.Cmd) {
	m.Saving, m.Error = true, ""
	m.Generation = screenstate.NextGeneration()
	return *m, cmd(m.Generation)
}

func (m *CapabilityPage) Update(msg tea.Msg) (CapabilityPage, tea.Cmd) {
	switch msg := msg.(type) {
	case capabilityLoadedMsg:
		if !m.Settle(msg.Gen, msg.Err, &m.Loading) {
			return *m, nil
		}
		m.Error = ""
		m.Items, m.Prefs, m.ExtensionEnabled = msg.Items, msg.Prefs, msg.ExtensionEnabled
		m.Revision, m.Diagnostics = msg.Revision, msg.Diagnostics
		m.SessionETag, m.GlobalETag, m.MCPETag = msg.SessionETag, msg.GlobalETag, msg.MCPETag
		cmd := m.reconcileSignIn()
		m.refreshRows()
		return *m, cmd
	case capabilitySavedMsg:
		return m.handleSaved(msg)
	case mcpSignInStartedMsg:
		return m.signInStarted(msg)
	case mcpSignInPolledMsg:
		return m.signInPolled(msg)
	case tea.PasteMsg:
		if m.Form == nil || m.Saving {
			return *m, nil
		}
		_, cmd := m.Form.update(msg)
		return *m, cmd
	case tea.KeyPressMsg:
		return m.keyPress(msg)
	}
	cmd := m.UpdateList(msg)
	return *m, cmd
}

func (m *CapabilityPage) handleSaved(msg capabilitySavedMsg) (CapabilityPage, tea.Cmd) {
	if msg.Gen == m.Generation {
		if apiErr, ok := errors.AsType[*daemon.APIError](msg.Err); ok && apiErr.Code == "catalog_changed" {
			m.Saving, m.Loading, m.Error = false, true, ""
			m.confirm.Dismiss()
			m.Notice, m.noticeWarns = "The list changed. Review it before trying again.", true
			m.Generation = screenstate.NextGeneration()
			return *m, m.loadCmd(m.Generation)
		}
	}
	if !m.Settle(msg.Gen, msg.Err, &m.Saving) {
		m.confirm.Failed = msg.Gen == m.Generation
		return *m, nil
	}
	m.Form = nil
	m.confirm.Dismiss()
	m.Notice = cmp.Or(msg.Notice, "Saved. Reload the session to apply the selection.")
	m.noticeWarns = msg.Warns
	m.Loading, m.Generation = true, screenstate.NextGeneration()
	return *m, tea.Batch(m.loadCmd(m.Generation), func() tea.Msg { return CapabilityPageChangedMsg{} })
}

func (m *CapabilityPage) keyPress(msg tea.KeyPressMsg) (CapabilityPage, tea.Cmd) {
	switch {
	case m.confirm.Asking() && !m.Saving:
		if m.confirm.Key(msg) {
			return m.confirmed()
		}
		if !m.confirm.Asking() {
			m.Error = ""
		}
		return *m, nil
	case m.Form != nil:
		return m.formKey(msg)
	case m.SignIn != nil && (msg.String() == "esc" || msg.String() == "ctrl+c"):
		return m.cancelSignIn()
	case msg.String() == "esc" || msg.String() == "ctrl+c" || (msg.String() == "ctrl+d" && m.Kind != "mcp"):
		return *m, func() tea.Msg { return CapabilityPageDoneMsg{} }
	case m.Loading || m.Saving:
		return *m, nil
	}
	return m.listKey(msg)
}

// formKey routes keys to the open form; esc closes it without saving.
func (m *CapabilityPage) formKey(msg tea.KeyPressMsg) (CapabilityPage, tea.Cmd) {
	if m.Saving {
		return *m, nil
	}
	if msg.String() == "esc" {
		m.Form, m.Error = nil, ""
		return *m, nil
	}
	submit, cmd := m.Form.update(msg)
	if !submit {
		return *m, cmd
	}
	sub, err := m.Form.submission(m.Items)
	if err != nil {
		m.Error = err.Error()
		return *m, nil
	}
	return m.save(func(gen int) tea.Cmd { return m.saveMCPCmd(sub, gen) })
}

// listKey acts on the highlighted row, or hands the key to the filter. The
// ctrl+o add key is the only one that differs from the shared list keys.
func (m *CapabilityPage) listKey(msg tea.KeyPressMsg) (CapabilityPage, tea.Cmd) {
	key := msg.String()
	item, ok := m.current()
	if m.Kind == "mcp" {
		if next, cmd, handled := m.mcpListKey(key, item, ok); handled {
			return next, cmd
		}
	}
	switch key {
	case "enter":
		m.askToggle(scopeGlobal)
	case "shift+enter", "alt+enter":
		m.askToggle(scopeSession)
	case "ctrl+x":
		if m.Kind != "mcp" && ok && m.canClear(item) {
			m.askToggle(scopeInherit)
		}
	case "ctrl+o", "ctrl+e", "ctrl+d", "ctrl+g", "ctrl+l", "ctrl+u":
		return *m, nil
	case "ctrl+t":
		if !m.ExtensionEnabled {
			m.confirm.Ask(actionEnableExtension, m.Kind, "enable", fmt.Sprintf("Enable the %s extension? This reloads this session to apply it.", m.Kind))
		}
	case "ctrl+r":
		m.Loading, m.Error, m.Notice = true, "", ""
		m.Generation = screenstate.NextGeneration()
		return *m, m.loadCmd(m.Generation)
	default:
		cmd := m.UpdateList(msg)
		return *m, cmd
	}
	return *m, nil
}

func (m *CapabilityPage) mcpListKey(key string, item capabilityItem, ok bool) (CapabilityPage, tea.Cmd, bool) {
	if key == "ctrl+o" {
		m.openForm(false)
		return *m, nil, true
	}
	if !isMCPItemKey(key) {
		return *m, nil, false
	}
	if !ok {
		return *m, nil, true
	}
	next, cmd := m.mcpItemKey(key, item)
	return next, cmd, true
}

func isMCPItemKey(key string) bool {
	switch key {
	case "ctrl+e", "ctrl+x", "ctrl+d", "ctrl+g", "ctrl+l", "ctrl+u":
		return true
	default:
		return false
	}
}

func (m *CapabilityPage) mcpItemKey(key string, item capabilityItem) (CapabilityPage, tea.Cmd) {
	if item.Editor != nil {
		return m.editorKey(key, item)
	}
	switch key {
	case "ctrl+e":
		m.openForm(true)
	case "ctrl+x", "ctrl+d":
		m.askDeleteServer(item)
	case "ctrl+g":
		if serverDisabled(item) {
			return m.enableServer(item)
		}
	case "ctrl+l":
		if m.SignIn == nil && canSignIn(item) {
			return m.startSignIn(item)
		}
	case "ctrl+u":
		if canSignIn(item) && item.Secrets.Auth.State == "signed_in" {
			m.confirm.Ask(actionSignOut, item.ID, "sign out", fmt.Sprintf("Its tools stop working until you sign in again. Sign out of %s?", item.Title))
		}
	}
	return *m, nil
}

// enableServer turns on a server that extensions.json has switched off.
func (m *CapabilityPage) enableServer(item capabilityItem) (CapabilityPage, tea.Cmd) {
	server := item.Server
	enabled := true
	server.Enabled = &enabled
	return m.save(func(gen int) tea.Cmd {
		return m.saveMCPCmd(mcpSubmission{Name: item.ID, Server: server, Secrets: daemon.MCPSecretsPatch{}}, gen)
	})
}

// askDeleteServer asks before removing an MCP server and its credentials.
func (m *CapabilityPage) askDeleteServer(item capabilityItem) {
	m.confirm.Ask(actionDeleteServer, item.ID, "delete", fmt.Sprintf("Its stored credentials will also be removed. Delete MCP server %s?", item.Title))
}

// askToggle asks before changing a row in one scope, or before dropping
// this session's own choice.
func (m *CapabilityPage) askToggle(scope string) {
	item, ok := m.current()
	if !ok || (scope != scopeInherit && !m.canToggle(item, scope)) {
		return
	}
	m.Error = ""
	if scope == scopeInherit {
		m.confirm.Ask(scope, item.ID, "follow global", fmt.Sprintf("This session will follow the global default for %s. Remove its own choice?", item.Title))
		return
	}
	verb := "enable"
	if m.enabledIn(item, scope) {
		verb = "disable"
	}
	sentence := strings.ToUpper(verb[:1]) + verb[1:]
	prompt := fmt.Sprintf("Sessions following global defaults will use this change. %s %s globally?", sentence, item.Title)
	if scope == scopeSession {
		prompt = fmt.Sprintf("%s %s for this session only? Reload this session to apply it.", sentence, item.Title)
	}
	m.confirm.Ask(scope, item.ID, verb, prompt)
}

// confirmed runs the change the question asked about. The question stays up
// while the change is in flight, so a failure can be retried with enter.
func (m *CapabilityPage) confirmed() (CapabilityPage, tea.Cmd) {
	target, what := m.confirm.Target, m.confirm.What
	switch what {
	case actionEnableExtension:
		return m.save(m.enableExtensionCmd)
	case actionDeleteServer:
		return m.save(func(gen int) tea.Cmd { return m.deleteMCPCmd(target, gen) })
	case actionSignOut:
		return m.save(func(gen int) tea.Cmd { return m.signOutCmd(target, gen) })
	}
	item, ok := m.itemNamed(target)
	if !ok {
		m.confirm.Dismiss()
		return *m, nil
	}
	if what == scopeInherit {
		return m.save(func(gen int) tea.Cmd { return m.choiceCmd(item, scopeSession, nil, gen) })
	}
	next := !m.enabledIn(item, what)
	return m.save(func(gen int) tea.Cmd { return m.choiceCmd(item, what, &next, gen) })
}

func (m *CapabilityPage) current() (capabilityItem, bool) {
	row, ok := m.HighlightedListRow()
	if !ok {
		return capabilityItem{}, false
	}
	return m.itemNamed(row.Key)
}

func (m *CapabilityPage) itemNamed(id string) (capabilityItem, bool) {
	i := slices.IndexFunc(m.Items, func(item capabilityItem) bool { return item.ID == id })
	if i < 0 {
		return capabilityItem{}, false
	}
	return m.Items[i], true
}

// refreshRows rebuilds the list from the items, keeping the cursor on its row.
func (m *CapabilityPage) refreshRows() {
	rows := make([]widgets.ListRow, len(m.Items))
	for i, item := range m.Items {
		rows[i] = m.entry(item)
	}
	m.SetRows(rows)
}

func (m *CapabilityPage) canToggle(item capabilityItem, scope string) bool {
	if m.Kind == "mcp" {
		return item.Editor == nil
	}
	candidate := item.Candidate
	return candidate.PreferenceKey != nil && candidate.ShadowedBy == nil && (candidate.Valid || m.enabledIn(item, scope))
}

// canClear is whether this session has its own choice to drop.
func (m *CapabilityPage) canClear(item capabilityItem) bool {
	candidate := item.Candidate
	return candidate.PreferenceKey != nil && candidate.ShadowedBy == nil && candidate.SessionOverride != nil
}

// enabledIn is whether the item is on in one scope: the global default, or
// this session's state.
func (m *CapabilityPage) enabledIn(item capabilityItem, scope string) bool {
	if item.Candidate.ID != "" || m.Kind != "mcp" {
		if scope == scopeGlobal {
			return item.Candidate.GlobalPreference == nil || *item.Candidate.GlobalPreference
		}
		return item.Candidate.EffectiveEnabled
	}
	if scope == scopeGlobal {
		if enabled, ok := m.Prefs.Global["mcp"][item.ID]; ok {
			return enabled
		}
	}
	return item.Server.Enabled == nil || *item.Server.Enabled
}

// serverDisabled is whether extensions.json switches an MCP server off.
func serverDisabled(item capabilityItem) bool {
	return item.Server.Enabled != nil && !*item.Server.Enabled
}

// hasSessionChoice is whether this session differs from the global default
// for the item, which the row shows at its right edge.
func (m *CapabilityPage) hasSessionChoice(item capabilityItem) bool {
	if m.Kind == "mcp" {
		return m.enabledIn(item, scopeSession) != m.enabledIn(item, scopeGlobal)
	}
	return item.Candidate.SessionOverride != nil
}

// entry is how an item reads in the list: its state in this session in
// front, daggered when that is the session's own choice.
func (m *CapabilityPage) entry(item capabilityItem) widgets.ListRow {
	if item.Editor != nil {
		return m.editorEntry(item)
	}
	entry := widgets.ListRow{LeadAction: chrome.Hint{Key: "shift+enter", Does: "this session"}, Key: item.ID, Lead: stateLead(m.enabledIn(item, scopeSession)), Name: item.Title, Detail: func(width int) []string { return m.details(item, "", width) }}
	if m.Kind == "mcp" {
		entry.Desc = item.Detail
		entry.Search = []string{item.Server.URL, item.Server.Command}
	} else {
		candidate := item.Candidate
		entry.Desc = candidate.Description
		entry.Search = []string{candidate.ID, candidate.Source}
		switch {
		case !candidate.Valid:
			entry.Lead = chrome.DefaultStyles.Warning.Render("invalid")
		case candidate.ShadowedBy != nil:
			entry.Lead = chrome.DefaultStyles.Faint.Render("shadowed")
		}
	}
	entry.Lead = daggered(entry.Lead, m.hasSessionChoice(item))
	return entry
}

// details is the pane: what the item is, where it comes from, and both of
// its states, which lead when a question asks to change one.
func (m *CapabilityPage) details(item capabilityItem, asked string, width int) []string {
	if item.Editor != nil {
		return m.editorDetails(item, width)
	}
	if m.Kind == "mcp" {
		return m.serverDetails(item, asked, width)
	}
	return m.candidateDetails(item, asked, width)
}

func (m *CapabilityPage) candidateDetails(item capabilityItem, asked string, width int) []string {
	c := item.Candidate
	global := chrome.OnOff(m.enabledIn(item, scopeGlobal))
	if c.GlobalPreference == nil {
		global += " (default)"
	}
	session := "follows global"
	if c.SessionOverride != nil {
		session = chrome.OnOff(*c.SessionOverride) + " (its own choice)"
	}
	scopes := scopeRows(global, session, asked, width)
	lines := widgets.PaneTitle(item.Title, c.Description, width)
	if asked != "" {
		lines, scopes = append(lines, scopes...), nil
	}
	lines = append(lines, widgets.FactRows("source", c.Source, width)...)
	if c.ResolvedSource != nil {
		lines = append(lines, widgets.FactRows("resolved", *c.ResolvedSource, width)...)
	}
	validity, shadow := "valid", "not shadowed"
	if !c.Valid {
		validity = "invalid"
	}
	if c.ShadowedBy != nil {
		shadow = "shadowed by " + *c.ShadowedBy
	}
	lines = append(lines, widgets.FactRows("validity", validity, width)...)
	lines = append(lines, widgets.FactRows("shadowing", shadow, width)...)
	lines = append(lines, scopes...)
	lines = append(lines, widgets.FactRows("enabled", chrome.OnOff(c.EffectiveEnabled)+" · eligible on reload: "+chrome.OnOff(c.Eligible), width)...)
	if c.Diagnostic != nil {
		lines = append(lines, widgets.FactRows("problem", c.Diagnostic.Detail, width)...)
	}
	for _, diagnostic := range m.Diagnostics {
		lines = append(lines, widgets.FactRows("discovery", diagnostic, width)...)
	}
	return append(append(lines, ""), widgets.PaneNote("Changes apply when the session reloads.", width)...)
}

func (m *CapabilityPage) serverDetails(item capabilityItem, asked string, width int) []string {
	server := item.Server
	scopes := scopeRows(chrome.OnOff(m.enabledIn(item, scopeGlobal)), chrome.OnOff(m.enabledIn(item, scopeSession)), asked, width)
	lines := widgets.PaneTitle(item.ID, item.Detail, width)
	if asked != "" {
		lines, scopes = append(lines, scopes...), nil
	}
	signIn := m.signingIn(item)
	if signIn != nil {
		lines = append(lines, m.activeMCPSignInRows(signIn, width)...)
	}
	lines = append(lines, widgets.FactRows("transport", server.Type, width)...)
	switch server.Type {
	case "stdio":
		lines = append(lines, widgets.FactRows("command", forms.JoinCommand(server.Command, server.Args), width)...)
		if server.CWD != "" {
			lines = append(lines, widgets.FactRows("cwd", server.CWD, width)...)
		}
	case "socket":
		lines = append(lines, widgets.FactRows("socket", server.Socket, width)...)
	default:
		lines = append(lines, widgets.FactRows("url", server.URL, width)...)
		if signIn == nil {
			lines = append(lines, m.signInRows(item, width)...)
		}
	}
	file := "enabled"
	if serverDisabled(item) {
		file = "disabled"
	}
	lines = append(lines, widgets.FactRows("config", file, width)...)
	lines = append(lines, widgets.FactRows("channel", chrome.OnOff(server.Channel), width)...)
	lines = append(lines, scopes...)
	lines = append(lines, widgets.FactRows("tools", serverTools(server), width)...)
	timeouts := fmt.Sprintf("startup %s · idle call %s · longest call %s", timeoutLabel(server.StartupTimeoutMs), timeoutLabel(server.CallTimeoutMs), timeoutLabel(server.MaxCallTimeoutMs))
	lines = append(lines, widgets.FactRows("timeouts", timeouts, width)...)
	if server.BearerTokenEnvVar != "" {
		lines = append(lines, widgets.FactRows("token env", server.BearerTokenEnvVar, width)...)
	}
	if server.ProtocolVersion != "" {
		lines = append(lines, widgets.FactRows("protocol", server.ProtocolVersion, width)...)
	}
	lines = append(lines, widgets.FactRows("secrets", storedLabel(item.Secrets), width)...)
	return append(append(lines, ""), widgets.PaneNote("ctrl+e edits this server. Changes apply when the session reloads.", width)...)
}

// serverTools names which tools the server offers the session.
func serverTools(server config.MCPServer) string {
	if len(server.EnabledTools) > 0 {
		return "only " + strings.Join(server.EnabledTools, ", ")
	}
	if len(server.DisabledTools) > 0 {
		return "all except " + strings.Join(server.DisabledTools, ", ")
	}
	return "all"
}

func timeoutLabel(ms int) string {
	if ms <= 0 {
		return "default"
	}
	return fmt.Sprintf("%dms", ms)
}

// storedLabel names the secrets the daemon holds for a server, never their
// contents.
func storedLabel(names daemon.MCPSecretNames) string {
	if !names.Any() {
		return "none stored"
	}
	var parts []string
	if names.BearerToken {
		parts = append(parts, "bearer token")
	}
	for _, header := range names.Headers {
		parts = append(parts, "header "+header)
	}
	for _, env := range names.Env {
		parts = append(parts, "env "+env)
	}
	return "stored privately · " + strings.Join(parts, ", ")
}

// hints are the keys this page answers now; the ones that do not apply to
// the highlighted row or this extension state are left out.
func (m *CapabilityPage) hints(item capabilityItem, ok bool) []chrome.Hint {
	mcp := m.Kind == "mcp"
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}}
	if ok && item.Editor != nil {
		return append(hints, m.editorHints(item)...)
	}
	if m.extensionOff() {
		hints = append(hints, chrome.Hint{Key: "ctrl+t", Does: "enable extension"})
	}
	if ok && m.canToggle(item, scopeGlobal) {
		hints = append(hints, chrome.Hint{Key: "enter", Does: "global"})
	}
	if mcp {
		hints = append(hints, chrome.Hint{Key: "ctrl+o", Does: "add server"})
		if ok {
			hints = append(hints, m.signInHints(item)...)
			hints = append(hints, chrome.Hint{Key: "ctrl+e", Does: "edit"}, chrome.Hint{Key: "ctrl+x", Does: "delete"})
		}
	}
	if ok {
		if m.canToggle(item, scopeSession) {
			hints = append(hints, chrome.Hint{Key: "shift+enter", Does: "this session"})
		}
		if !mcp && m.canClear(item) {
			hints = append(hints, chrome.Hint{Key: "ctrl+x", Does: "follow global"})
		}
		if serverDisabled(item) {
			hints = append(hints, chrome.Hint{Key: "ctrl+g", Does: "enable server"})
		}
	}
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
}

// extensionOff is whether a loaded page found its extension switched off.
func (m *CapabilityPage) extensionOff() bool {
	return !m.ExtensionEnabled && !m.Loading && m.Error == ""
}

// status is the footer's one line about the page: work in flight, the last
// failure or notice, a reason the list is not live, or the count.
func (m *CapabilityPage) status() (string, bool) {
	switch {
	case m.Saving:
		return chrome.DefaultStyles.Busy.Render("saving and reloading…"), true
	case m.Loading:
		return chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Notice != "":
		return chrome.Notice(m.Notice, m.noticeWarns), true
	case m.extensionOff() && m.offWarning() != "":
		return chrome.DefaultStyles.Warning.Render(m.offWarning()), true
	case len(m.Diagnostics) > 0:
		return chrome.DefaultStyles.Warning.Render(m.diagnosticLine()), true
	}
	return chrome.DefaultStyles.Faint.Render(widgets.Counted(len(m.Items), capabilityNouns[m.Kind])), false
}

// offWarning names what the page's extension being off switches off. On the
// /mcp page that is the configured servers: the editor's are served by
// editor-mcp and keep working, so a page listing only those has nothing to warn of.
func (m *CapabilityPage) offWarning() string {
	if m.Kind != "mcp" {
		return "extension is off"
	}
	if len(m.Items) > 0 && !slices.ContainsFunc(m.Items, func(item capabilityItem) bool { return item.Editor == nil }) {
		return ""
	}
	return "configured MCP servers are off"
}

func (m *CapabilityPage) diagnosticLine() string {
	if len(m.Diagnostics) == 1 {
		return m.Diagnostics[0]
	}
	return fmt.Sprintf("%d problems: %s", len(m.Diagnostics), m.Diagnostics[0])
}

func (m *CapabilityPage) footer(render chrome.FooterRenderer, width int) string {
	if m.confirm.Asking() && !m.Saving {
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	if m.Form != nil {
		keys := m.Form.footer(render, width)
		switch {
		case m.Saving:
			busy := chrome.DefaultStyles.Busy.Render("saving and reloading…")
			return " " + ansi.Truncate(busy, max(1, width-2), "…") + "\n" + keys
		case m.Error != "":
			return m.errorRows(width, keys)
		}
		return keys
	}
	item, ok := m.current()
	if m.Error != "" && !m.Saving && !m.Loading {
		return m.errorRows(width, render(width, m.hints(item, ok), "", false))
	}
	status, urgent := m.status()
	return render(width, m.hints(item, ok), status, urgent)
}

// errorRows is the last failure above `keys`, read whole: why a server did
// not connect ends it. A terminal too short for all of it keeps its last
// rows, under the header and over one row of the page. The failure is shown
// as text, without its escape sequences or control characters.
func (m *CapabilityPage) errorRows(width int, keys string) string {
	rows := strings.Split(ansi.Wrap(chrome.SingleLine(m.Error), max(1, width-3), " "), "\n")
	room := max(1, m.Height-m.headerRows()-2-strings.Count(keys, "\n"))
	if len(rows) > room {
		rows = rows[len(rows)-room:]
		rows[0] = "…" + rows[0]
	}
	for i, row := range rows {
		rows[i] = " " + chrome.DefaultStyles.Error.Render(row)
	}
	return strings.Join(append(rows, keys), "\n")
}

// headerRows is how many rows terminalui.Page keeps above the page and
// before the footer at this height: the title, the filter without a form,
// and the blanks between them.
func (m *CapabilityPage) headerRows() int {
	rows := 1
	if m.Height >= 12 {
		rows += 2
	}
	if m.Form == nil {
		rows++
		if m.Height >= 9 {
			rows++
		}
	}
	return rows
}

// summary is the highlighted row's source or address, for a width too
// narrow for the detail pane.
func (m *CapabilityPage) summary() string {
	item, ok := m.current()
	switch {
	case !ok:
		return ""
	case m.Kind == "mcp":
		return item.Detail
	}
	return item.Candidate.Source
}

// formList is the open form in the list's place, clipped to its rows.
func (m *CapabilityPage) formList(width, height int, pick *terminalui.RowPick) []string {
	rows := widgets.Inset(m.Form.view(width-1, pick))
	return rows[:min(len(rows), height)]
}

func (m *CapabilityPage) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *CapabilityPage) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	width := max(1, m.Width)
	lv := m.ListView
	noun := capabilityNouns[m.Kind]
	empty := "no " + noun + "s found"
	switch {
	case m.Loading:
		empty = "loading " + noun + "s…"
	case m.Error != "" && len(m.Items) == 0:
		empty = "could not load " + noun + "s"
	}
	frame := lv.ListFrame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render("/"+m.Kind), daggerLegend(slices.ContainsFunc(m.Items, m.hasSessionChoice)), m.footer(render, width), empty)
	if m.Form != nil {
		frame.Filter, frame.Detail, frame.List = "", nil, func(w, h int) []string { return m.formList(w, h, frame.Pick) }
	} else {
		frame.Summary = m.summary()
	}
	if item, ok := m.current(); ok && m.confirm.Asking() && slices.Contains([]string{scopeGlobal, scopeSession, scopeInherit}, m.confirm.What) {
		frame.Detail = widgets.DetailPane(func(width int) []string { return m.details(item, m.confirm.What, width) })
	}
	return frame
}

func capabilityChoiceID(item capabilityItem, scope string) string {
	if scope == scopeGlobal {
		return item.Candidate.ID
	}
	return item.ID
}

func (m *CapabilityPage) storedSecrets(name string) daemon.MCPSecretNames {
	if item, ok := m.itemNamed(name); ok {
		return item.Secrets
	}
	return daemon.MCPSecretNames{}
}

func (m *CapabilityPage) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
