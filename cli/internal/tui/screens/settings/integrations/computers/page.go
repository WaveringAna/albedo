// Package computers links this computer with the user's others.
package computers

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/tui/screens/screenstate"
	"albedo/cli/internal/tui/screens/settings/forms"

	tea "charm.land/bubbletea/v2"
)

// Linking takes two computers, so half of each step happens on the other one
// and this screen learns of it only by reading again: quickly while a ticket,
// a join or a request is open.
const (
	quick = 1500 * time.Millisecond
	idle  = 10 * time.Second
	// waits is how long the other computer has to accept, as the daemon counts it.
	waits = 5 * time.Minute
)

// The rows that start a link, ahead of the computers.
const (
	addRow  = "add"
	joinRow = "join"
)

type DoneMsg struct{}

// Model is the computers screen: the linked ones, the one asking to join, and
// the two ways to link another.
type Model struct {
	widgets.ListView
	screenstate.PageStatus

	conn    *daemon.Connection
	tick    screenstate.TickFunc
	now     func() time.Time
	found   *protocol.MeshMembership
	confirm chrome.Confirm
	form    *linkForm
	// ticket is the open invitation, and showing says it takes the screen.
	ticket  *protocol.MeshInvitation
	showing bool
	// joining is the computer that has to accept this one, until deadline.
	joining  *protocol.MeshJoin
	deadline time.Time
	// elsewhere says the daemon answers this only to its own computer.
	elsewhere bool
}

type loadedMsg struct {
	err   error
	found protocol.MeshMembership
	gen   int
}

type pollMsg struct{ gen int }

type savedMsg struct {
	err    error
	ticket *protocol.MeshInvitation
	joined *protocol.MeshJoin
	notice string
	gen    int
}

func New(conn *daemon.Connection, tick screenstate.TickFunc) Model {
	return Model{conn: conn, tick: tick, now: time.Now, PageStatus: screenstate.NewPageStatus(true), ListView: widgets.NewListView("find a computer")}
}

func (m *Model) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

func (m *Model) Init() tea.Cmd { return m.load() }

func (m *Model) load() tea.Cmd {
	conn, gen := m.conn, m.Generation
	return func() tea.Msg {
		found, err := daemon.Computers(context.Background(), conn)
		return loadedMsg{found: found, err: err, gen: gen}
	}
}

// again schedules the next read of this generation.
func (m *Model) again() tea.Cmd {
	wait := idle
	if m.ticket != nil || m.joining != nil || m.found != nil && len(m.found.Pending) > 0 {
		wait = quick
	}
	gen := m.Generation
	return m.tick(wait, func(time.Time) tea.Msg { return pollMsg{gen: gen} })
}

func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case loadedMsg:
		return *m, m.loaded(msg)
	case pollMsg:
		if msg.gen != m.Generation {
			return *m, nil
		}
		return *m, m.load()
	case savedMsg:
		return *m, m.saved(msg)
	case tea.KeyPressMsg:
		return m.key(msg)
	case tea.PasteMsg:
		if m.form == nil || m.Saving {
			return *m, nil
		}
		return *m, m.form.edit(msg)
	}
	return *m, nil
}

func (m *Model) loaded(msg loadedMsg) tea.Cmd {
	if msg.gen != m.Generation {
		return nil
	}
	m.Loading = false
	if msg.err != nil {
		if refused, ok := errors.AsType[*daemon.APIError](msg.err); ok && refused.StatusCode == http.StatusForbidden {
			m.elsewhere = true
			return nil
		}
		// The service restarts and answers again on its own. Only a screen with
		// nothing to show has to say so.
		if m.found == nil {
			m.Error = msg.err.Error()
			return nil
		}
		return m.again()
	}
	m.take(msg.found)
	return m.again()
}

func (m *Model) take(found protocol.MeshMembership) {
	before := m.found
	m.found = &found
	now := m.now()
	// A ticket works once, so whoever used it is the one asking.
	if m.ticket != nil && (len(found.Pending) > 0 || !now.Before(time.Unix(m.ticket.ExpiresAt, 0))) {
		m.ticket, m.showing = nil, false
	}
	if before != nil {
		for _, peer := range found.Peers {
			if known(before.Peers, peer.ID) {
				continue
			}
			m.Error, m.Notice = "", peer.Name+" is linked."
			if m.joining != nil && m.joining.ID == peer.ID {
				m.joining = nil
			}
		}
	}
	if m.joining != nil && !now.Before(m.deadline) {
		m.Error = m.joining.Name + " did not accept in time. Ask it for a new ticket."
		m.joining = nil
	}
	m.SetRows(m.rows())
	if len(found.Pending) > 0 && (before == nil || len(before.Pending) == 0) {
		m.FocusKey(found.Pending[0].ID)
	}
}

func known(peers []protocol.MeshPeer, id string) bool {
	return slices.ContainsFunc(peers, func(peer protocol.MeshPeer) bool { return peer.ID == id })
}

// change runs one request and reads the computers again after it.
func (m *Model) change(run func(context.Context) savedMsg) tea.Cmd {
	m.Error, m.Notice, m.Saving = "", "", true
	m.Generation = screenstate.NextGeneration()
	gen := m.Generation
	return func() tea.Msg {
		msg := run(context.Background())
		msg.gen = gen
		return msg
	}
}

func (m *Model) saved(msg savedMsg) tea.Cmd {
	if !m.Settle(msg.gen, msg.err, &m.Saving) {
		if msg.gen == m.Generation {
			return m.again()
		}
		return nil
	}
	m.form, m.Notice = nil, msg.notice
	if msg.ticket != nil {
		m.ticket, m.showing = msg.ticket, true
	}
	if msg.joined != nil {
		m.joining, m.deadline = msg.joined, m.now().Add(waits)
	}
	return m.load()
}

func (m *Model) key(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	key := msg.String()
	switch {
	case m.showing:
		return *m, m.ticketKey(key)
	case m.form != nil:
		return *m, m.formKey(msg)
	case m.confirm.Asking():
		return *m, m.confirmKey(msg)
	case key == "esc" || key == "ctrl+c":
		// Nothing reads for a screen nobody sees.
		m.Generation = screenstate.NextGeneration()
		return *m, func() tea.Msg { return DoneMsg{} }
	case m.Saving || m.Loading || m.elsewhere:
		return *m, nil
	case key == "ctrl+r":
		m.Error, m.Notice, m.Loading = "", "", true
		m.Generation = screenstate.NextGeneration()
		return *m, m.load()
	case m.found == nil:
		return *m, nil
	}
	return *m, m.browseKey(msg)
}

func (m *Model) browseKey(msg tea.KeyPressMsg) tea.Cmd {
	row, _ := m.HighlightedListRow()
	switch msg.String() {
	case "ctrl+o":
		return m.add()
	case "enter":
		return m.choose(row.Key)
	case "ctrl+d":
		if i := slices.IndexFunc(m.found.Peers, func(peer protocol.MeshPeer) bool { return peer.ID == row.Key }); i >= 0 {
			name := m.found.Peers[i].Name
			m.confirm.Ask("remove", row.Key, "remove", "Its sessions leave your lists, and it needs a new Albedo home to link again. Remove "+name+"?")
		}
		return nil
	}
	return m.UpdateList(msg)
}

func (m *Model) choose(row string) tea.Cmd {
	switch row {
	case addRow:
		return m.add()
	case joinRow:
		if m.joining == nil {
			m.Error, m.Notice = "", ""
			m.form = newLinkForm(!m.found.Enabled, true)
		}
		return nil
	}
	conn := m.conn
	for _, asking := range m.found.Pending {
		if asking.ID == row {
			return m.change(func(ctx context.Context) savedMsg {
				_, err := daemon.AcceptComputer(ctx, conn, asking.Code)
				return savedMsg{err: err}
			})
		}
	}
	return nil
}

// add shows the open ticket, or makes one. The first link also names this
// computer.
func (m *Model) add() tea.Cmd {
	switch {
	case m.ticket != nil:
		m.showing = true
	case !m.found.Enabled:
		m.Error, m.Notice = "", ""
		m.form = newLinkForm(true, false)
	default:
		return m.invite("")
	}
	return nil
}

func (m *Model) invite(name string) tea.Cmd {
	conn := m.conn
	return m.change(func(ctx context.Context) savedMsg {
		ticket, err := daemon.InviteComputer(ctx, conn, name)
		return savedMsg{err: err, ticket: &ticket}
	})
}

func (m *Model) ticketKey(key string) tea.Cmd {
	switch key {
	case "ctrl+l":
		m.Notice = "Ticket copied."
		return terminalclient.CopyText(m.ticket.Ticket)
	case "enter", "esc":
		m.showing, m.Notice = false, ""
	}
	return nil
}

func (m *Model) formKey(msg tea.KeyPressMsg) tea.Cmd {
	if m.Saving {
		return nil
	}
	if msg.String() == "esc" {
		m.form, m.Error = nil, ""
		return nil
	}
	submit, cmd := m.form.key(msg)
	if !submit {
		return cmd
	}
	name, ticket, err := m.form.values()
	if err != nil {
		m.Error = err.Error()
		return nil
	}
	if !m.form.joins {
		return m.invite(name)
	}
	conn := m.conn
	return m.change(func(ctx context.Context) savedMsg {
		joined, err := daemon.JoinComputer(ctx, conn, ticket, name)
		return savedMsg{err: err, joined: &joined}
	})
}

func (m *Model) confirmKey(msg tea.KeyPressMsg) tea.Cmd {
	if !m.confirm.Key(msg) {
		return nil
	}
	conn, id := m.conn, m.confirm.Target
	m.confirm.Dismiss()
	return m.change(func(ctx context.Context) savedMsg {
		removed, err := daemon.RemoveComputer(ctx, conn, id)
		return savedMsg{err: err, notice: "Removed " + removed.Name + "."}
	})
}

// linkForm names this computer the first time, and takes the ticket of the
// computer it joins.
type linkForm struct {
	forms.Form

	fields []string
	joins  bool
}

const (
	nameField   = "name"
	ticketField = "ticket"
)

func newLinkForm(first, joins bool) *linkForm {
	f := &linkForm{joins: joins}
	if joins {
		f.fields = append(f.fields, ticketField)
	}
	if first {
		f.fields = append(f.fields, nameField)
	}
	f.Form = forms.New(f.fields)
	if input := f.Inputs[ticketField]; input != nil {
		input.Placeholder = "paste the other computer's ticket"
	}
	if input := f.Inputs[nameField]; input != nil {
		input.Placeholder = "its hostname when blank"
	}
	f.FocusField(f.fields[0])
	return f
}

func (f *linkForm) edit(msg tea.Msg) tea.Cmd {
	input := f.Inputs[f.fields[f.Focus]]
	next, cmd := input.Update(msg)
	*input = next
	return cmd
}

func (f *linkForm) key(msg tea.KeyPressMsg) (submit bool, cmd tea.Cmd) {
	submit, handled := f.Key(msg, f.fields, 0)
	if !handled {
		cmd = f.edit(msg)
	}
	return submit, cmd
}

func (f *linkForm) values() (name, ticket string, err error) {
	if f.Inputs[nameField] != nil {
		name = f.Value(nameField)
	}
	if name != "" && !nameFits(name) {
		return "", "", errors.New("use up to 63 letters, digits, dashes or underscores for the name")
	}
	if f.joins {
		if ticket = f.Value(ticketField); ticket == "" {
			return "", "", errors.New("paste the ticket first")
		}
	}
	return name, ticket, nil
}

func nameFits(name string) bool {
	if len(name) > 63 || name[0] == '-' || name[0] == '_' {
		return false
	}
	return !slices.ContainsFunc([]rune(name), func(r rune) bool {
		return r != '-' && r != '_' && (r < '0' || r > '9') && (r < 'a' || r > 'z') && (r < 'A' || r > 'Z')
	})
}
