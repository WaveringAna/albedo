// Package export makes a redacted copy of a session, shows it for review and
// saves what the person approves.
package export

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"time"

	"charm.land/bubbles/v2/textinput"
	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/tui/screens/screenstate"
)

// Model is the /export screen. The list starts a copy of the whole session or
// its latest turn, which also downloads the model that finds secrets when it
// is missing, and holds the copies made before. Opening one follows it, pages
// through the redacted copy, takes the person's approval and saves the
// archive where they choose. Nothing is saved before approval.
type Model struct {
	widgets.ListView
	screenstate.PageStatus

	Conn  *daemon.Connection
	Local *daemon.ExportModel
	// Tick schedules the screen's polls; nil uses the real clock.
	Tick screenstate.TickFunc
	// open is the export in the list's place; nil shows the list.
	open      *view
	SessionID string
	Exports   []daemon.TraceExport
	confirm   chrome.Confirm
	Loaded    bool
	// readFailed says Error is a failed read, which the next good one clears.
	readFailed bool
	// polling is the poll this screen waits for; a tick with another id is
	// from one that was superseded.
	polling int
}

type (
	DoneMsg struct{}
	OpenMsg struct{}

	loadedMsg struct {
		Err     error
		Local   daemon.ExportModel
		Exports []daemon.TraceExport
		Gen     int
	}
	changedMsg struct {
		Err    error
		Open   *daemon.TraceExport
		Local  *daemon.ExportModel
		Notice string
		Gen    int
		// Approved asks for the save path next.
		Approved bool
	}
	tickMsg struct{ ID int }
)

// Rows that are not an export.
const (
	wholeSession = "new:session"
	latestTurn   = "new:turn"
	localModel   = "model"
)

// What a question asks about.
const (
	askApprove = "approve"
	askCancel  = "cancel"
	askDelete  = "delete"
	askRemove  = "remove"
	askReplace = "replace"
)

const (
	pollEvery     = time.Second
	transferEvery = 150 * time.Millisecond
)

func New(conn *daemon.Connection, sessionID string) Model {
	return Model{
		Conn:       conn,
		SessionID:  sessionID,
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("find an export"),
	}
}

func (m *Model) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
	if m.open != nil && m.open.path != nil {
		m.open.path.SetWidth(pathWidth(width))
	}
}

func (m *Model) Init() tea.Cmd { return m.loadCmd(m.Generation) }

// Close stops a save in flight; the screen is going away.
func (m *Model) Close() {
	if m.open != nil && m.open.transfer != nil {
		m.open.transfer.cancel()
	}
}

func (m *Model) loadCmd(gen int) tea.Cmd {
	conn, session := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return loadedMsg{Gen: gen, Err: errors.New(screenstate.Unreachable)}
		}
		local, err := daemon.GetExportModel(context.Background(), conn)
		if err != nil {
			return loadedMsg{Gen: gen, Err: err}
		}
		exports, err := daemon.ListTraceExports(context.Background(), conn, session)
		return loadedMsg{Gen: gen, Local: local, Exports: exports, Err: err}
	}
}

// reload reads the list again; quiet leaves the footer still for a poll.
func (m *Model) reload(quiet bool) tea.Cmd {
	m.Generation = screenstate.NextGeneration()
	m.Loading = !quiet
	return m.loadCmd(m.Generation)
}

// poll waits a moment, then reads again what is still changing.
func (m *Model) poll(every time.Duration) tea.Cmd {
	m.polling = screenstate.NextGeneration()
	id := m.polling
	return screenstate.After(m.Tick, every, func(time.Time) tea.Msg { return tickMsg{ID: id} })
}

func running(e daemon.TraceExport) bool { return e.State == "running" }

func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case loadedMsg:
		return *m, m.loaded(msg)
	case changedMsg:
		return *m, m.changed(msg)
	case tickMsg:
		if msg.ID != m.polling {
			return *m, nil
		}
		return *m, m.ticked()
	case readMsg:
		return *m, m.read(msg)
	case previewMsg:
		return *m, m.previewed(msg)
	case savedMsg:
		m.saved(msg)
		return *m, nil
	case tea.KeyPressMsg:
		return *m, m.key(msg)
	}
	if m.open == nil {
		return *m, m.UpdateList(msg)
	}
	if m.open.path != nil {
		var cmd tea.Cmd
		*m.open.path, cmd = m.open.path.Update(msg)
		return *m, cmd
	}
	return *m, nil
}

func (m *Model) loaded(msg loadedMsg) tea.Cmd {
	if msg.Gen != m.Generation {
		return nil
	}
	first := !m.Loaded
	m.Loading = false
	if msg.Err != nil {
		m.Error, m.readFailed = failure(msg.Err), true
		if m.open == nil && slices.ContainsFunc(m.Exports, running) {
			return m.poll(pollEvery)
		}
		return nil
	}
	if m.readFailed {
		m.Error, m.readFailed = "", false
	}
	m.Loaded = true
	m.Local, m.Exports = &msg.Local, msg.Exports
	m.setRows()
	i := slices.IndexFunc(m.Exports, running)
	switch {
	case i < 0 || m.open != nil:
		return nil
	case first:
		// Coming back to a running export goes straight to it.
		return m.openExport(m.Exports[i])
	}
	return m.poll(pollEvery)
}

// ticked reads again whatever the screen is following.
func (m *Model) ticked() tea.Cmd {
	v := m.open
	switch {
	case v != nil && v.transfer != nil:
		return m.poll(transferEvery)
	case v != nil && running(v.export):
		return m.readCmd(v)
	case v == nil && !m.Loading && !m.Saving:
		return m.reload(true)
	}
	return nil
}

// changed settles a change, then reads again what it touched.
func (m *Model) changed(msg changedMsg) tea.Cmd {
	if msg.Gen != m.Generation {
		return nil
	}
	m.Saving = false
	m.Notice = msg.Notice
	if msg.Err != nil {
		m.Error, m.Notice = failure(msg.Err), ""
	}
	if msg.Local != nil {
		m.Local = msg.Local
		m.setRows()
	}
	switch {
	case msg.Open != nil && (m.open == nil || m.open.export.ID != msg.Open.ID):
		return m.openExport(*msg.Open)
	case msg.Open != nil:
		cmd := m.adopt(*msg.Open)
		if msg.Approved {
			return tea.Batch(cmd, m.askPath())
		}
		return cmd
	case m.open != nil:
		return m.readCmd(m.open)
	}
	return m.reload(true)
}

// begin runs one change under a new generation.
func (m *Model) begin(change func(context.Context, *daemon.Connection) changedMsg) tea.Cmd {
	m.Error, m.Notice, m.Saving = "", "", true
	m.Generation = screenstate.NextGeneration()
	gen, conn := m.Generation, m.Conn
	return func() tea.Msg {
		if conn == nil {
			return changedMsg{Gen: gen, Err: errors.New(screenstate.Unreachable)}
		}
		result := change(context.Background(), conn)
		result.Gen = gen
		return result
	}
}

func (m *Model) key(msg tea.KeyPressMsg) tea.Cmd {
	switch {
	case m.confirm.Asking():
		if m.confirm.Key(msg) {
			return m.confirmed()
		}
		return nil
	case m.open != nil:
		return m.openKey(msg)
	}
	switch msg.String() {
	case "esc", "ctrl+c":
		return func() tea.Msg { return DoneMsg{} }
	case "ctrl+r":
		if m.Loading {
			return nil
		}
		m.Error, m.Notice = "", ""
		return m.reload(false)
	case "enter":
		if row, ok := m.HighlightedListRow(); ok && m.Loaded && !m.Saving {
			return m.choose(row.Key)
		}
		return nil
	case "ctrl+d":
		if row, ok := m.HighlightedListRow(); ok && m.Loaded && !m.Saving {
			m.askDrop(row.Key)
		}
		return nil
	}
	return m.UpdateList(msg)
}

// choose is enter on a row: start a copy, or open one.
func (m *Model) choose(key string) tea.Cmd {
	switch key {
	case wholeSession:
		return m.start("session")
	case latestTurn:
		return m.start("turn")
	}
	if e, ok := m.export(key); ok {
		m.Error, m.Notice = "", ""
		return m.openExport(e)
	}
	return nil
}

// start begins a copy under an id chosen here, so a lost reply can be asked
// again without starting a second one. While one runs, it opens that instead.
func (m *Model) start(scope string) tea.Cmd {
	if i := slices.IndexFunc(m.Exports, running); i >= 0 {
		return m.openExport(m.Exports[i])
	}
	if !m.Local.Runnable {
		m.Error = notRunnable
		return nil
	}
	id, err := daemon.NewID()
	if err != nil {
		m.Error = err.Error()
		return nil
	}
	session := m.SessionID
	return m.begin(func(ctx context.Context, conn *daemon.Connection) changedMsg {
		export, err := daemon.CreateTraceExport(ctx, conn, session, id, scope)
		if err != nil {
			return changedMsg{Err: err}
		}
		return changedMsg{Open: &export}
	})
}

// askDrop asks before removing the row's export, or the model.
func (m *Model) askDrop(key string) {
	m.Error, m.Notice = "", ""
	if key == localModel {
		if m.removable() {
			m.confirm.Ask(askRemove, "", "remove", fmt.Sprintf("Remove the model from %s? The next export downloads it again.", machine))
		}
		return
	}
	e, ok := m.export(key)
	switch {
	case !ok:
	case running(e):
		m.confirm.Ask(askCancel, e.ID, "cancel export", "Cancel this export? Your session is unchanged.")
	default:
		m.confirm.Ask(askDelete, e.ID, "delete", "Delete this redacted copy? Your session is unchanged.")
	}
}

// removable reports model files that albedo itself downloaded.
func (m *Model) removable() bool {
	return chrome.Text(m.Local.Owner) != "hugging_face" && m.Local.BytesMissing < m.Local.BytesTotal
}

// confirmed runs what the question asked about.
func (m *Model) confirmed() tea.Cmd {
	what, target := m.confirm.What, m.confirm.Target
	m.confirm.Dismiss()
	switch what {
	case askApprove:
		return m.approve()
	case askReplace:
		return m.save(target, true)
	case askCancel:
		return m.begin(func(ctx context.Context, conn *daemon.Connection) changedMsg {
			export, err := daemon.CancelTraceExport(ctx, conn, target)
			if err != nil {
				return changedMsg{Err: err}
			}
			return changedMsg{Open: &export}
		})
	case askRemove:
		return m.begin(func(ctx context.Context, conn *daemon.Connection) changedMsg {
			local, err := daemon.RemoveExportModel(ctx, conn)
			if err != nil {
				return changedMsg{Err: err}
			}
			return changedMsg{Local: &local, Notice: "Model removed."}
		})
	case askDelete:
		m.open = nil
		return m.begin(func(ctx context.Context, conn *daemon.Connection) changedMsg {
			if err := daemon.DeleteTraceExport(ctx, conn, target); err != nil {
				return changedMsg{Err: err}
			}
			return changedMsg{Notice: "Redacted copy deleted."}
		})
	}
	return nil
}

// export is the listed export with this id.
func (m *Model) export(id string) (daemon.TraceExport, bool) {
	i := slices.IndexFunc(m.Exports, func(e daemon.TraceExport) bool { return e.ID == id })
	if i < 0 {
		return daemon.TraceExport{}, false
	}
	return m.Exports[i], true
}

// newPath is the field that takes where to save.
func newPath(value string, width int) (*textinput.Model, tea.Cmd) {
	input := chrome.NewField()
	input.SetWidth(pathWidth(width))
	input.SetValue(value)
	return &input, input.Focus()
}

func pathWidth(width int) int { return max(10, width-14) }
