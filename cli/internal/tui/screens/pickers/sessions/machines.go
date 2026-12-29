package sessions

import (
	"cmp"
	"slices"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/terminalui"

	tea "charm.land/bubbletea/v2"
)

// Machine is a paired computer and what the list shows of it: its sessions
// while it answers, or the copies saved here while it does not.
type Machine struct {
	ID, Name string
	Sessions []daemon.Session
	Saved    []protocol.MeshReplica
	Online   bool
}

// Place is the machine a listed session belongs to. Saved is set when the row
// is a copy kept here.
type Place struct {
	Saved    *protocol.MeshReplica
	ID, Name string
}

// PlaceReader prepares a read of another machine's session. The read itself
// runs off the update loop.
type PlaceReader func(place Place, id, older string) func() (*daemon.HistoryPage, error)

// Home is where a list belongs: Machine names its computer when that is not
// this one, Nested says escape returns to the list it was opened from, and Read
// loads previews of other machines' sessions.
type Home struct {
	Read    PlaceReader
	Machine string
	Nested  bool
}

// newOn prefixes the action that starts a session on a machine.
const newOn = "new@"

// NewOn is the machine a "new session on" action names.
func (m *Viewer) NewOn(action string) (Machine, bool) {
	i := slices.IndexFunc(m.machines, func(machine Machine) bool { return newOn+machine.ID == action })
	if i < 0 {
		return Machine{}, false
	}
	return m.machines[i], true
}

// SetMachines keeps what the paired computers list, beside this daemon's own
// sessions.
func (m *Viewer) SetMachines(machines []Machine) {
	m.machines = machines
	m.stale = true
	if !m.first {
		m.ensure()
	}
}

// PlaceOf is the machine a row's session is on; ok is false for one of this
// daemon's own.
func (m *Viewer) PlaceOf(id string) (Place, bool) {
	place, ok := m.places[id]
	return place, ok
}

// onMachine leads a place with the computer it is on, when that is not this one.
func (m *Viewer) onMachine(place string) string {
	if m.home.Machine == "" {
		return place
	}
	return chrome.SingleLine(m.home.Machine) + ":" + place
}

// SetStatus is a line for the footer until the next key.
func (m *Viewer) SetStatus(text string) { m.status, m.problem = text, "" }

// SetProblem is a failure for the footer until the next key.
func (m *Viewer) SetProblem(text string) { m.status, m.problem = "", text }

// indexMachines adds the machines' sessions to listed, and returns the saved
// copies apart. A session this daemon lists stays its own: after a move both
// daemons know it, and the row here opens it where it went.
func (m *Viewer) indexMachines(listed []*daemon.Session) (all, saved []*daemon.Session) {
	m.elsewhere, m.places = nil, map[string]Place{}
	for _, machine := range m.machines {
		for _, session := range machine.Sessions {
			if !session.Archived {
				m.place(session, Place{ID: machine.ID, Name: machine.Name})
			}
		}
	}
	live := len(m.elsewhere)
	for _, machine := range m.machines {
		for i := range machine.Saved {
			row := &machine.Saved[i]
			session := daemon.Session{ID: row.Session, Title: row.Name, LastAssistantAt: &row.SyncedAt}
			if row.Count != nil {
				session.TranscriptCount = int(*row.Count)
			}
			m.place(session, Place{ID: machine.ID, Name: machine.Name, Saved: row})
		}
	}
	rows := make([]*daemon.Session, len(m.elsewhere))
	for i := range m.elsewhere {
		rows[i] = &m.elsewhere[i]
	}
	if live > 0 {
		// Each daemon lists by activity, so the merged list sorts by it too.
		listed = append(listed, rows[:live]...)
		slices.SortStableFunc(listed, func(a, b *daemon.Session) int {
			return cmp.Compare(stampOf(*b).activity, stampOf(*a).activity)
		})
	}
	return listed, rows[live:]
}

// place adds another machine's row, unless the session has one already.
func (m *Viewer) place(session daemon.Session, at Place) {
	_, here := m.sessionIndex[session.ID]
	_, there := m.places[session.ID]
	if here || there || m.active != nil && m.active.ID == session.ID {
		return
	}
	m.places[session.ID] = at
	m.elsewhere = append(m.elsewhere, session)
}

// elsewhereSession finds a row that is not this daemon's.
func (m *Viewer) elsewhereSession(id string) (daemon.Session, bool) {
	if _, ok := m.places[id]; ok {
		if i := slices.IndexFunc(m.elsewhere, func(s daemon.Session) bool { return s.ID == id }); i >= 0 {
			return m.elsewhere[i], true
		}
	}
	return daemon.Session{}, false
}

// machineActions are the new-session rows for the machines that answer.
func (m *Viewer) machineActions() []widgets.PickerItem {
	var items []widgets.PickerItem
	for _, machine := range m.machines {
		if machine.Online {
			items = append(items, widgets.PickerItem{ID: newOn + machine.ID, Label: "new session on " + chrome.SingleLine(machine.Name), Detail: "pick a folder there"})
		}
	}
	return items
}

// refuseElsewhere says why a row action does nothing on another machine's
// session, and whether it was one.
func (m *Viewer) refuseElsewhere(id string) bool {
	place, ok := m.places[id]
	if ok && place.Saved != nil {
		m.status = "a saved copy is read only"
	} else if ok {
		m.status = "open it on " + chrome.SingleLine(place.Name) + " to change it"
	}
	return ok
}

// readKey scrolls the saved copy that fills the screen, and leaves it.
func (m *Viewer) readKey(msg tea.KeyPressMsg) tea.Cmd {
	page := max(1, m.detailBounds.Dy()-2)
	switch msg.String() {
	case "esc":
		m.reading = ""
	case "up", "ctrl+p":
		return m.scrollPreview(m.reading, 1)
	case "down", "ctrl+n":
		return m.scrollPreview(m.reading, -1)
	case "pgup":
		return m.scrollPreview(m.reading, page)
	case "pgdown":
		return m.scrollPreview(m.reading, -page)
	}
	return nil
}

// readPage is the saved copy on the whole screen.
func (m *Viewer) readPage(render chrome.FooterRenderer, width int) terminalui.Page {
	place := m.places[m.reading]
	now := m.clock()
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "scroll"}, {Key: "pgup", Does: "earlier"}, {Key: "esc", Does: "back"}}
	return terminalui.Page{
		Title:      chrome.Located("albedo", chrome.SingleLine(place.Name)+" · saved copy"),
		List:       func(w, h int) []string { return m.preview(w, h, now) },
		ListBounds: &m.detailBounds,
		Footer:     render(width, hints, chrome.DefaultStyles.Faint.Render("read only"), false),
	}
}
