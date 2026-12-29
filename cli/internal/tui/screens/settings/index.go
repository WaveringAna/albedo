// Package settings indexes provider, extension, and display configuration.
package settings

import (
	"context"
	"maps"
	"slices"
	"strings"

	"albedo/cli/internal/tui/screens/settings/accounts"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalui"

	tea "charm.land/bubbletea/v2"
)

// Destination identifies an entry in the settings index.
type Destination string

const (
	Providers          Destination = Destination(accounts.Providers)
	ToolSignIns        Destination = Destination(accounts.ToolSignIns)
	ManageExtensions   Destination = "manage extensions"
	ExtensionDirectory Destination = "extensions"
	ExtensionFields    Destination = "all settings"
	TerminalDisplay    Destination = "terminal display"
	ChatDisplay        Destination = "chat display"
	PrometheusMetrics  Destination = "Prometheus metrics"
	Computers          Destination = "computers"
)

type Index struct {
	widgets.ListView

	panes       []Pane
	problem     string
	generation  int
	width       int
	inDirectory bool
}

type (
	OpenMsg  struct{}
	CloseMsg struct{}
)

type RefreshPanesMsg struct{}

type PanesMsg struct {
	err   error
	panes []Pane
	gen   int
}

type Service string

const (
	MCP       Service = "mcp"
	Discord   Service = "discord"
	Webhooks  Service = "webhooks"
	WebSearch Service = "web-search"
)

type Pane struct {
	Service                   Service
	Owner, Label, Description string
	HasAccount, HasFields     bool
}

var servicePanes = map[string]Pane{
	"mcp":        {Label: "MCP servers", Description: "tool servers available to sessions", Service: MCP},
	"discord":    {Label: "Discord", Description: "connect Discord channels and direct messages to a session", Service: Discord},
	"webhooks":   {Label: "webhooks", Description: "wake sessions with signed events", Service: Webhooks},
	"web-search": {Label: "web search", Description: "choose which services search and in what order", Service: WebSearch},
}

func extensionPanes(inventory []daemon.GlobalExtension, sections []daemon.ExtensionSettingsSection, auth daemon.SignIns, hasSession bool) []Pane {
	declared := declaredSettingsByName(sections)
	byOwner := make(map[string]Pane)
	for _, item := range inventory {
		if pane, ok := inventoryExtensionPane(item, declared, hasSession); ok {
			byOwner[item.ID] = pane
		}
	}
	mergeServiceAccountPanes(byOwner, auth)
	panes := slices.Collect(maps.Values(byOwner))
	slices.SortFunc(panes, func(a, b Pane) int {
		if order := strings.Compare(strings.ToLower(a.Label), strings.ToLower(b.Label)); order != 0 {
			return order
		}
		return strings.Compare(a.Owner, b.Owner)
	})
	return panes
}

func declaredSettingsByName(sections []daemon.ExtensionSettingsSection) map[string]daemon.ExtensionSettingsSection {
	declared := make(map[string]daemon.ExtensionSettingsSection, len(sections))
	for _, section := range sections {
		declared[section.Name] = section
	}
	return declared
}

func inventoryExtensionPane(item daemon.GlobalExtension, declared map[string]daemon.ExtensionSettingsSection, hasSession bool) (Pane, bool) {
	if !item.Enabled || item.Quarantined {
		return Pane{}, false
	}
	pane, specialized := servicePanes[item.ID]
	if !specialized || !hasSession {
		section, ok := declared[item.ID]
		if !ok || len(section.Fields) == 0 {
			return Pane{}, false
		}
		pane = Pane{Label: section.Label, Description: section.Description}
	}
	pane.Owner = item.ID
	pane.HasFields = len(declared[item.ID].Fields) > 0
	return pane, true
}

func mergeServiceAccountPanes(byOwner map[string]Pane, auth daemon.SignIns) {
	addAccount := func(id, label string) {
		pane, ok := byOwner[id]
		if !ok {
			pane = Pane{Owner: id, Label: label, Description: "service account"}
		}
		pane.HasAccount = true
		byOwner[id] = pane
	}
	for _, login := range auth.Providers {
		if login.Kind == "service" {
			addAccount(login.ID, accounts.ProviderName(login.ID, login.Label))
		}
	}
	for _, account := range auth.Accounts {
		if account.Kind == "service" {
			addAccount(account.Provider, accounts.ProviderName(account.Provider, ""))
		}
	}
}

func NewIndex(hasSession bool) Index {
	m := Index{ListView: widgets.NewListView("find a setting")}
	m.setDestinations(hasSession)
	return m
}

func (m *Index) setDestinations(hasSession bool) {
	var rows []widgets.ListRow
	addRow := func(section, key, label, description string, includes ...string) {
		rows = append(rows, widgets.ListRow{
			Key: key, Name: label,
			Detail: func(int) []string { return []string{description} },
			Search: append(slices.Clone(includes), section, description),
		})
	}
	add := func(section string, dest Destination, description string, includes ...string) {
		addRow(section, string(dest), string(dest), description, includes...)
	}
	if !m.inDirectory {
		add("connections", Providers, "subscriptions, API keys and account rotation", "Claude", "ChatGPT", "Gemini", "API keys and endpoints")
		add("connections", Computers, "link your computers and see their sessions together", "machines", "mesh", "invite", "join", "ticket")
		add("agent", ExtensionDirectory, "configure an extension or browse all settings")
		add("preferences", TerminalDisplay, "appearance and behavior in this terminal", "model names", "session filter")
		add("preferences", ChatDisplay, "sender labels and live output shared across clients", "assistant name", "live output", "streaming")
		add("preferences", PrometheusMetrics, "opt in to loopback metrics on shared daemon restart", "observability")
	}
	for _, pane := range m.panes {
		addRow("", "extension/"+pane.Owner, pane.Label, pane.Description, pane.Owner)
		rows[len(rows)-1].Hidden = !m.inDirectory
	}
	if hasSession {
		add("", ManageExtensions, "choose which extensions are enabled", "daemon defaults", "session overrides")
		rows[len(rows)-1].Hidden = !m.inDirectory
	}
	add("", ExtensionFields, "search every declared setting, including daemon settings")
	rows[len(rows)-1].Hidden = !m.inDirectory
	m.SetRows(rows)
}

func (m *Index) SetSize(width, height int) {
	m.width = width
	m.SetListSize(width, height)
}

func (m *Index) Update(msg tea.Msg) (Index, tea.Cmd) {
	if key, ok := msg.(tea.KeyPressMsg); ok {
		switch key.String() {
		case "esc", "ctrl+c":
			if m.inDirectory {
				return *m, func() tea.Msg { return ExtensionDirectory }
			}
			return *m, func() tea.Msg { return CloseMsg{} }
		case "ctrl+r":
			return *m, func() tea.Msg { return RefreshPanesMsg{} }
		case "enter":
			if row, ok := m.HighlightedListRow(); ok {
				return *m, func() tea.Msg { return Destination(row.Key) }
			}
			return *m, nil
		}
	}
	cmd := m.UpdateList(msg)
	return *m, cmd
}

func (m *Index) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Index) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	footer := m.footer(render, m.width)
	title := "/settings"
	if m.inDirectory {
		title += " › extensions"
	}
	page := m.ListFrame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render(title), m.problem, footer, "")
	page.Detail = nil
	if row, ok := m.HighlightedListRow(); ok {
		page.Summary = row.Detail(m.width)[0]
	}
	return page
}

func (m *Index) LoadPanes(conn *daemon.Connection, hasSession bool) tea.Cmd {
	m.generation = screenstate.NextGeneration()
	gen := m.generation
	return func() tea.Msg {
		inventory, err := daemon.GlobalExtensions(context.Background(), conn)
		if err != nil {
			return PanesMsg{gen: gen, err: err}
		}
		fields, err := daemon.GetExtensionSettings(context.Background(), conn)
		if err != nil {
			return PanesMsg{gen: gen, err: err}
		}
		auth, err := daemon.SignInList(context.Background(), conn)
		return PanesMsg{gen: gen, panes: extensionPanes(inventory, fields.Sections, auth, hasSession), err: err}
	}
}

func (m *Index) PaneFor(owner string) *Pane {
	for i := range m.panes {
		if m.panes[i].Owner == owner {
			return &m.panes[i]
		}
	}
	return nil
}

func (m *Index) ToggleDirectory(hasSession bool) {
	m.inDirectory = !m.inDirectory
	m.ClearFilter("")
	m.setDestinations(hasSession)
	m.Cursor = 0
	if !m.inDirectory {
		m.Refilter(string(ExtensionDirectory))
	}
}

func (m *Index) AcceptPanes(msg PanesMsg, hasSession bool) {
	if msg.gen != m.generation {
		return
	}
	if msg.err == nil || msg.panes != nil {
		m.setPanes(msg.panes, hasSession)
	}
	if msg.err != nil {
		m.problem = "couldn’t load extension panes: " + msg.err.Error()
	} else {
		m.problem = ""
	}
}

func (m *Index) footer(render chrome.FooterRenderer, width int) string {
	var hints []chrome.Hint
	if m.HasVisibleRows() {
		hints = append(hints, chrome.Hint{Key: chrome.VerticalKeys, Does: "select"}, chrome.Hint{Key: "enter", Does: "open"})
	}
	if m.problem != "" {
		hints = append(hints, chrome.Hint{Key: "ctrl+r", Does: "retry"})
	}
	return render(width, append(hints, chrome.Hint{Key: "esc", Does: "back"}), "", false)
}

func (m *Index) Keys(width int, render chrome.FooterRenderer) string {
	return m.footer(render, width)
}

func (m *Index) SetInventory(inventory []daemon.GlobalExtension, sections []daemon.ExtensionSettingsSection, auth daemon.SignIns, hasSession bool) {
	m.setPanes(extensionPanes(inventory, sections, auth, hasSession), hasSession)
}

func (m *Index) setPanes(panes []Pane, hasSession bool) {
	m.panes = panes
	m.setDestinations(hasSession)
}
