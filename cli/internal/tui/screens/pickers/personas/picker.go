package personas

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"strings"

	"charm.land/bubbles/v2/textinput"
	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalui/pickersearch"
	"albedo/cli/internal/tui/screens/screenstate"
)

// NewSessionMsg reports that a new session should be created, with an optional persona.
type NewSessionMsg struct {
	Workspace string
	PersonaID string
	Gen       int
}

// CreationUncertainMsg reports that the daemon has not said whether the session
// was created, and that it is being asked again.
type CreationUncertainMsg struct{}

// LoadFailedMsg reports that the persona catalog could not be loaded.
type LoadFailedMsg struct {
	Err        error
	Gen        int
	ForSession bool
}

// CancelMsg reports that the user cancelled the persona picker.
type CancelMsg struct {
	Gen        int
	ForSession bool
}

// SessionUpdatedMsg reports that an active session's persona was changed.
type SessionUpdatedMsg struct {
	Session daemon.Session
	Gen     int
}

// SessionUpdateFailedMsg reports that changing an active session's persona failed.
type SessionUpdateFailedMsg struct {
	Err       error
	SessionID string
	Gen       int
}

type personasLoadedMsg struct {
	Err        error
	Personas   []daemon.Persona
	Gen        int
	ForSession bool
}

type pickerSelectedMsg struct {
	ID         string
	Gen        int
	ForSession bool
}

type sessionPersonaUpdatedMsg struct {
	Err       error
	SessionID string
	Session   daemon.Session
	Gen       int
}

type pickerItem struct {
	id     string
	label  string
	detail string
}

// Picker selects a persona for a new session or the active session.
type Picker struct {
	conn       *daemon.Connection
	workspace  string
	session    daemon.Session
	title      string
	items      []pickerItem
	filtered   []pickerItem
	search     textinput.Model
	errMsg     string
	cursor     int
	width      int
	height     int
	gen        int
	forSession bool
	loading    bool
	changing   bool
	// creating says the choice is made and its session is being created.
	creating bool
	// checking says the creation's outcome is unknown and being read again.
	checking bool
	defaults bool
	closed   bool
}

func newSearchInput(width int) textinput.Model {
	ti := chrome.NewTextInput()
	ti.Placeholder = ""
	ti.Focus()
	ti.Prompt = ""
	if width > 0 {
		ti.SetWidth(max(1, width-8))
	}
	return ti
}

// NewForNewSession creates a persona picker for starting a new session in workspace.
func NewForNewSession(conn *daemon.Connection, workspace string) Picker {
	return Picker{
		conn:      conn,
		workspace: workspace,
		search:    newSearchInput(0),
		gen:       screenstate.NextGeneration(),
		loading:   true,
	}
}

// NewForSession creates a persona picker for changing the active session's persona.
// It keeps the session configuration observed when opened so saves remain conditional.
func NewForSession(conn *daemon.Connection, session daemon.Session) Picker {
	return Picker{
		conn:       conn,
		workspace:  session.Workspace,
		session:    session,
		search:     newSearchInput(0),
		gen:        screenstate.NextGeneration(),
		forSession: true,
		loading:    true,
	}
}

// Generation identifies the current picker request or mutation.
func (m *Picker) Generation() int { return m.gen }

// Changing reports whether a session persona update is in flight.
func (m *Picker) Changing() bool { return m.changing }

// Creating reports whether the chosen session is being created.
func (m *Picker) Creating() bool { return m.creating }

func (m *Picker) SetSize(width, height int) {
	m.width = width
	m.height = height
	m.search.SetWidth(max(1, width-8))
}

func (m *Picker) Init() tea.Cmd {
	return listPersonasCmd(m.conn, m.workspace, m.gen, m.forSession)
}

func listPersonasCmd(conn *daemon.Connection, workspace string, gen int, forSession bool) tea.Cmd {
	return func() tea.Msg {
		if conn == nil {
			return personasLoadedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen, ForSession: forSession}
		}
		personas, err := daemon.ListPersonas(context.Background(), conn, workspace)
		if unavailable, ok := errors.AsType[*daemon.APIError](err); ok && unavailable.StatusCode == http.StatusNotFound {
			err = nil
		}
		return personasLoadedMsg{Personas: personas, Err: err, Gen: gen, ForSession: forSession}
	}
}

func (m *Picker) Update(msg tea.Msg) (Picker, tea.Cmd) {
	switch msg := msg.(type) {
	case personasLoadedMsg:
		return m.handleLoaded(msg)
	case pickerSelectedMsg:
		return m.handleSelected(msg)
	case sessionPersonaUpdatedMsg:
		return m.handleSessionUpdated(msg)
	case CreationUncertainMsg:
		m.checking = m.creating
		return *m, nil
	}
	return m.handleInput(msg)
}

func (m *Picker) handleLoaded(msg personasLoadedMsg) (Picker, tea.Cmd) {
	if !m.loading || m.closed || msg.ForSession != m.forSession || msg.Gen != m.gen {
		return *m, nil
	}
	m.loading = false
	if msg.Err != nil {
		m.closed = true
		gen, forSession, err := m.gen, m.forSession, msg.Err
		return *m, func() tea.Msg { return LoadFailedMsg{Gen: gen, ForSession: forSession, Err: err} }
	}
	if len(msg.Personas) == 0 && !m.forSession {
		m.creating = true
		gen, workspace := m.gen, m.workspace
		return *m, func() tea.Msg { return NewSessionMsg{Gen: gen, Workspace: workspace} }
	}
	m.populate(msg.Personas)
	return *m, textinput.Blink
}

func (m *Picker) populate(catalog []daemon.Persona) {
	items := []pickerItem{{id: "", label: "No persona", detail: "Use the standard instructions"}}
	for _, p := range catalog {
		detail := p.Description
		if p.Model != nil {
			detail += " · " + *p.Model
		}
		items = append(items, pickerItem{id: p.ID, label: p.Name, detail: detail})
	}
	title := "Choose a persona for the new session"
	if m.forSession {
		title = "Choose a persona for this session"
		for i, persona := range catalog {
			if m.session.HasPromptSource(persona) {
				items[i+1].detail += " · current"
			}
		}
	}
	m.title = title
	m.items = items
	m.search = newSearchInput(m.width)
	m.cursor = 0
	m.applyFilter()
}

func (m *Picker) handleSelected(msg pickerSelectedMsg) (Picker, tea.Cmd) {
	if m.loading || m.changing || m.creating || m.closed || msg.ForSession != m.forSession || msg.Gen != m.gen {
		return *m, nil
	}
	if m.forSession {
		m.changing = true
		m.errMsg = ""
		// Invalidate choices queued before the mutation, even if it fails.
		m.gen = screenstate.NextGeneration()
		gen, conn, session, defaults := m.gen, m.conn, m.session, m.defaults && msg.ID != ""
		return *m, func() tea.Msg {
			updated, err := daemon.SelectSessionPersona(context.Background(), conn, session, msg.ID, defaults)
			return sessionPersonaUpdatedMsg{Session: updated, Err: err, Gen: gen, SessionID: session.ID}
		}
	}
	m.creating = true
	gen, workspace, id := m.gen, m.workspace, msg.ID
	return *m, func() tea.Msg { return NewSessionMsg{Gen: gen, Workspace: workspace, PersonaID: id} }
}

func (m *Picker) handleSessionUpdated(msg sessionPersonaUpdatedMsg) (Picker, tea.Cmd) {
	if !m.forSession || !m.changing || m.closed || msg.Gen != m.gen || msg.SessionID != m.session.ID {
		return *m, nil
	}
	m.changing = false
	if msg.Err != nil {
		m.errMsg = "Could not change persona: " + msg.Err.Error()
		gen, sessionID, err := m.gen, msg.SessionID, msg.Err
		return *m, func() tea.Msg { return SessionUpdateFailedMsg{Gen: gen, SessionID: sessionID, Err: err} }
	}
	m.closed = true
	gen, updated := m.gen, msg.Session
	return *m, func() tea.Msg { return SessionUpdatedMsg{Gen: gen, Session: updated} }
}

func (m *Picker) handleInput(msg tea.Msg) (Picker, tea.Cmd) {
	if m.changing {
		if key, ok := msg.(tea.KeyPressMsg); ok && key.String() == "ctrl+c" {
			return *m, tea.Quit
		}
		return *m, nil
	}
	if m.closed {
		return *m, nil
	}
	if m.loading || m.creating {
		if key, ok := msg.(tea.KeyPressMsg); ok {
			switch key.String() {
			case "esc", "ctrl+c", "ctrl+d":
				m.loading, m.creating = false, false
				m.closed = true
				gen, forSession := m.gen, m.forSession
				return *m, func() tea.Msg { return CancelMsg{Gen: gen, ForSession: forSession} }
			}
		}
		return *m, nil
	}
	if key, ok := msg.(tea.KeyPressMsg); ok {
		return m.handleBrowseKey(key)
	}
	var tiCmd tea.Cmd
	m.search, tiCmd = m.search.Update(msg)
	m.applyFilter()
	return *m, tiCmd
}

func (m *Picker) handleBrowseKey(key tea.KeyPressMsg) (Picker, tea.Cmd) {
	switch key.String() {
	case "ctrl+o":
		if m.forSession {
			m.defaults = !m.defaults
			return *m, nil
		}
	case "esc", "ctrl+c", "ctrl+d":
		m.closed = true
		gen, forSession := m.gen, m.forSession
		return *m, func() tea.Msg { return CancelMsg{Gen: gen, ForSession: forSession} }
	case "enter":
		if item, ok := m.highlighted(); ok {
			gen, forSession, id := m.gen, m.forSession, item.id
			return *m, func() tea.Msg { return pickerSelectedMsg{ID: id, Gen: gen, ForSession: forSession} }
		}
		return *m, nil
	case "up", "ctrl+p":
		if m.cursor > 0 {
			m.cursor--
		}
		return *m, nil
	case "down", "ctrl+n":
		if m.cursor < len(m.filtered)-1 {
			m.cursor++
		}
		return *m, nil
	}
	var tiCmd tea.Cmd
	m.search, tiCmd = m.search.Update(key)
	m.applyFilter()
	return *m, tiCmd
}

func (m *Picker) highlighted() (pickerItem, bool) {
	if m.cursor >= 0 && m.cursor < len(m.filtered) {
		return m.filtered[m.cursor], true
	}
	return pickerItem{}, false
}

func (m *Picker) applyFilter() {
	old := ""
	if item, ok := m.highlighted(); ok {
		old = item.id
	}
	words := pickersearch.Words(m.search.Value())
	m.filtered = nil
	for _, item := range m.items {
		if _, _, matched := pickersearch.Match(words, item.label, item.detail, item.id); matched {
			m.filtered = append(m.filtered, item)
		}
	}
	m.cursor = max(0, slices.IndexFunc(m.filtered, func(item pickerItem) bool { return item.id == old }))
}

func (m *Picker) ViewWithFooter(render chrome.FooterRenderer) string {
	if m.changing {
		return chrome.DefaultStyles.Faint.Render("Changing persona…") + "\n" + m.Keys(m.width, render)
	}
	if m.creating {
		status := "Creating the session…"
		if m.checking {
			status = "Not sure whether that session was created. Checking…"
		}
		return chrome.DefaultStyles.Faint.Render(status) + "\n" + m.Keys(m.width, render)
	}
	if m.loading {
		return chrome.DefaultStyles.Faint.Render("Loading personas…") + "\n" + m.Keys(m.width, render)
	}
	var b strings.Builder
	if m.title != "" {
		b.WriteString(m.title)
		b.WriteByte('\n')
	}
	lines := make([]string, len(m.filtered))
	for i, item := range m.filtered {
		lines[i] = pickerRow(item)
	}
	b.WriteString(selectableRows(lines, m.cursor, m.height, m.width))
	b.WriteByte('\n')
	b.WriteString(chrome.PromptLead())
	b.WriteString(m.search.View())
	b.WriteByte('\n')
	b.WriteString(m.Keys(m.width, render))
	return b.String()
}

func (m *Picker) Keys(width int, render chrome.FooterRenderer) string {
	if m.changing {
		return render(width, []chrome.Hint{{Key: "ctrl+c", Does: "quit"}}, "", false)
	}
	if m.loading || m.creating {
		return render(width, []chrome.Hint{{Key: "esc", Does: "cancel"}}, "", false)
	}
	hints := []chrome.Hint{
		{Key: chrome.VerticalKeys, Does: "select"},
		{Key: "enter", Does: "choose"},
		{Key: "esc", Does: "cancel"},
	}
	status, urgent := "", false
	if m.forSession {
		defaults := "off"
		if m.defaults {
			defaults = "on"
		}
		hints = append(hints, chrome.Hint{Key: "ctrl+o", Does: "apply persona model/effort defaults: " + defaults})
		status, urgent = chrome.DefaultStyles.Faint.Render("defaults: "+defaults), true
		if m.errMsg != "" {
			status += " · " + chrome.DefaultStyles.Error.Render(m.errMsg)
		}
	}
	return render(width, hints, status, urgent)
}

func pickerRow(item pickerItem) string {
	line := item.label
	if item.detail != "" {
		line += chrome.DefaultStyles.Faint.Render("  " + item.detail)
	}
	return line
}

func selectableRows(lines []string, selected, height, width int) string {
	if height <= 0 {
		height = 24
	}
	available := max(1, height-8)
	first := min(max(0, selected-available+1), max(0, len(lines)-available))
	if len(lines) == 0 {
		return chrome.DefaultStyles.Faint.Render("no matches")
	}
	var b strings.Builder
	bar := chrome.SelectBar() + " "
	for i := first; i < min(len(lines), first+available); i++ {
		lead := "  "
		if i == selected {
			lead = bar
		}
		line := lead + lines[i]
		if width > 0 {
			line = ansi.Truncate(line, width, "…")
		}
		if i == selected {
			line = chrome.SelectedLine(line, width)
		}
		if i > first {
			b.WriteByte('\n')
		}
		b.WriteString(line)
	}
	return b.String()
}
