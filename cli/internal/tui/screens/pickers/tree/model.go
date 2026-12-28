// Package tree implements checkpoint rewind and fork selection.
package tree

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

var whitespaceRegex = regexp.MustCompile(`[\p{Cc}\p{Cf}\p{Z}]+`)

// previewText is a checkpoint's preview on one line, whole.
func previewText(value string) string {
	clean := strings.TrimSpace(whitespaceRegex.ReplaceAllString(value, " "))
	if clean == "" {
		return "(empty)"
	}
	return clean
}

// readablePreview is previewText cut short for a question.
func readablePreview(value string) string {
	runes := []rune(previewText(value))
	if len(runes) <= 96 {
		return string(runes)
	}
	return string(runes[:95]) + "…"
}

type CancelMsg struct{}

type RewindSuccessMsg struct {
	Outcome    daemon.RewindOutcome
	Generation int
}

type ForkSuccessMsg struct {
	Session    daemon.Session
	Generation int
}

type treeLoadedMsg struct {
	Err        error
	NextCursor *int64
	Items      []protocol.Checkpoint
	Gen        int
}

type treeRewoundMsg struct {
	Err     error
	Outcome daemon.RewindOutcome
	Gen     int
}

type treeForkedMsg struct {
	Err     error
	Session daemon.Session
	Gen     int
}

// Model lists a session's checkpoints. Enter asks, and a second
// enter branches the session from the checkpoint under the cursor.
type Model struct {
	widgets.ListView
	screenstate.PageStatus

	NextCursor  *int64
	Conn        *daemon.Connection
	SessionID   string
	ForkError   string
	confirm     chrome.Confirm
	Cursors     []int64
	Checkpoints []protocol.Checkpoint
	PageIndex   int
	Forking     bool
	Rewinding   bool
	Summarizing bool
	ForkOnly    bool
}

func New(conn *daemon.Connection, sessionID string) Model {
	return Model{
		Conn:       conn,
		SessionID:  sessionID,
		Cursors:    []int64{0},
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("find a checkpoint"),
	}
}

// NewFork lists the same checkpoints, but only forks from them.
func NewFork(conn *daemon.Connection, sessionID string) Model {
	m := New(conn, sessionID)
	m.ForkOnly = true
	return m
}

func (m *Model) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

// Confirming reports a question waiting for enter or esc.
func (m *Model) Confirming() bool { return m.confirm.Asking() }

func (m *Model) Init() tea.Cmd {
	return m.loadTreeCmd(0, m.Generation)
}

func (m *Model) loadPage(after int64) (Model, tea.Cmd) {
	m.Loading, m.Error = true, ""
	m.Generation = screenstate.NextGeneration()
	return *m, m.loadTreeCmd(after, m.Generation)
}

func (m *Model) loadTreeCmd(after int64, gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return treeLoadedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}

		items, next, err := daemon.GetSessionTree(context.Background(), conn, sessionID, after, 50)
		return treeLoadedMsg{Items: items, NextCursor: next, Err: err, Gen: gen}
	}
}

func (m *Model) rewindCmd(checkpointID string, summarize bool, gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return treeRewoundMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		outcome, err := daemon.RewindSession(context.Background(), conn, sessionID, checkpointID, summarize)
		return treeRewoundMsg{Outcome: outcome, Err: err, Gen: gen}
	}
}

func (m *Model) forkCmd(checkpointID string, gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return treeForkedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		branch, err := daemon.ForkSession(context.Background(), conn, sessionID, daemon.ForkRequest{Checkpoint: checkpointID})
		return treeForkedMsg{Session: branch, Err: err, Gen: gen}
	}
}

// current is the checkpoint under the cursor.
func (m *Model) current() (protocol.Checkpoint, bool) {
	row, ok := m.HighlightedListRow()
	if !ok {
		return protocol.Checkpoint{}, false
	}
	i := slices.IndexFunc(m.Checkpoints, func(cp protocol.Checkpoint) bool { return cp.CheckpointID == row.Key })
	if i < 0 {
		return protocol.Checkpoint{}, false
	}
	return m.Checkpoints[i], true
}

func (m *Model) setCheckpoints(items []protocol.Checkpoint) {
	m.Checkpoints = items
	rows := make([]widgets.ListRow, len(items))
	for i, cp := range items {
		rows[i] = widgets.ListRow{
			Key:    cp.CheckpointID,
			Lead:   chrome.DefaultStyles.Faint.Render(cp.TurnType),
			Name:   previewText(cp.Preview.Text),
			Search: []string{cp.TurnType},
			Detail: func(width int) []string { return checkpointDetails(cp, width, m.ForkOnly) },
		}
	}
	m.SetRows(rows)
}

// checkpointDetails is the pane: the checkpoint's type and whole preview,
// and what rewinding or branching from it does.
func checkpointDetails(cp protocol.Checkpoint, width int, forkOnly bool) []string {
	lines := widgets.PaneTitle(previewText(cp.Preview.Text), "", width)
	lines = append(lines, widgets.FactRows("type", cp.TurnType, width)...)
	lines = append(lines, "")
	if forkOnly {
		return append(lines, widgets.PaneNote("This creates a new session with a fresh Python namespace. Workspace files stay unchanged.", width)...)
	}
	return append(lines, widgets.PaneNote("Everything from this message on moves to an archived session, and the message returns to the composer. Workspace files and the Python namespace are not rewound.", width)...)
}

// fork branches the session from the checkpoint the question named.
func (m *Model) fork() tea.Cmd {
	cp, ok := m.current()
	if !ok || cp.CheckpointID != m.confirm.Target {
		m.confirm.Dismiss()
		return nil
	}
	m.Forking, m.ForkError, m.Error = true, "", ""
	m.Generation = screenstate.NextGeneration()
	return m.forkCmd(cp.CheckpointID, m.Generation)
}

func (m *Model) rewind(summarize bool) tea.Cmd {
	cp, ok := m.current()
	if !ok || cp.CheckpointID != m.confirm.Target {
		m.confirm.Dismiss()
		return nil
	}
	m.Rewinding, m.Summarizing = true, summarize
	m.Generation = screenstate.NextGeneration()
	return m.rewindCmd(cp.CheckpointID, summarize, m.Generation)
}

func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case treeLoadedMsg:
		if !m.Settle(msg.Gen, msg.Err, &m.Loading) {
			return *m, nil
		}
		m.setCheckpoints(msg.Items)
		m.NextCursor = msg.NextCursor
		m.confirm.Dismiss()
		m.ForkError, m.Error = "", ""
		return *m, nil

	case treeRewoundMsg:
		if msg.Gen != m.Generation {
			return *m, nil
		}
		m.Rewinding, m.Summarizing = false, false
		if msg.Err != nil {
			m.ForkError = chrome.OperationError(msg.Err, "", "Rewind failed; try again.")
			return *m, nil
		}
		return *m, func() tea.Msg { return RewindSuccessMsg{Outcome: msg.Outcome, Generation: msg.Gen} }

	case treeForkedMsg:
		if msg.Gen != m.Generation {
			return *m, nil
		}
		m.Forking = false
		if msg.Err != nil {
			// The question stays open, so enter retries.
			m.ForkError = chrome.OperationError(msg.Err, "", "Branch may have been created; check the session list before branching again.")
			return *m, nil
		}
		return *m, func() tea.Msg { return ForkSuccessMsg{Session: msg.Session, Generation: msg.Gen} }

	case tea.KeyPressMsg:
		return m.key(msg)
	}
	cmd := m.UpdateList(msg)
	return *m, cmd
}

func (m *Model) key(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	key := msg.String()
	switch {
	case m.confirm.Asking() && !m.Forking && !m.Rewinding:
		return m.confirmKey(msg)
	case key == "esc" || key == "ctrl+c" || key == "ctrl+d":
		return *m, func() tea.Msg { return CancelMsg{} }
	case m.Forking || m.Rewinding || m.Loading:
		return *m, nil
	}
	return m.browseKey(msg)
}

func (m *Model) browseKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	switch key := msg.String(); key {
	case "enter", "ctrl+s", "ctrl+g":
		m.askCheckpointAction(key)
		return *m, nil
	case "ctrl+r":
		return m.loadPage(m.Cursors[m.PageIndex])
	case "pgdown":
		// Past the last row, paging moves on to the next server page.
		if m.NextCursor != nil && m.AtLastRow() {
			next := *m.NextCursor
			m.Cursors = append(m.Cursors[:m.PageIndex+1], next)
			m.PageIndex++
			return m.loadPage(next)
		}
	case "pgup":
		if m.PageIndex > 0 && m.Cursor == 0 {
			m.PageIndex--
			return m.loadPage(m.Cursors[m.PageIndex])
		}
	}
	cmd := m.UpdateList(msg)
	return *m, cmd
}

func (m *Model) confirmKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	if m.confirm.Key(msg) {
		if m.confirm.What == "branch" {
			return *m, m.fork()
		}
		return *m, m.rewind(m.confirm.What == "summary")
	}
	if !m.confirm.Asking() {
		m.ForkError = ""
	}
	return *m, nil
}

func (m *Model) askCheckpointAction(key string) {
	cp, ok := m.current()
	if !ok || (key != "enter" && m.ForkOnly) {
		return
	}
	m.ForkError = ""
	switch {
	case key == "ctrl+g" || m.ForkOnly:
		m.confirm.Ask("branch", cp.CheckpointID, "branch", fmt.Sprintf("Branch after %s · %s?", cp.TurnType, readablePreview(cp.Preview.Text)))
	case key == "ctrl+s":
		m.confirm.Ask("summary", cp.CheckpointID, "summary", fmt.Sprintf("Rewind to before %q and summarize what you leave?", readablePreview(cp.Preview.Text)))
	default:
		m.confirm.Ask("rewind", cp.CheckpointID, "rewind", fmt.Sprintf("Rewind to before %q? Everything after it moves to an archived session.", readablePreview(cp.Preview.Text)))
	}
}

func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	if m.confirm.Asking() && !m.Forking && !m.Rewinding {
		return m.confirm.RenderFooter(render, width, m.ForkError)
	}
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}, {Key: "enter", Does: "rewind"}, {Key: "ctrl+s", Does: "rewind + summarize"}, {Key: "ctrl+g", Does: "fork"}, {Key: "esc", Does: "back"}, {Key: chrome.PageKeys, Does: "page"}, {Key: "ctrl+r", Does: "refresh"}}
	if m.ForkOnly {
		hints = []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}, {Key: "enter", Does: "branch"}, {Key: "esc", Does: "back"}, {Key: chrome.PageKeys, Does: "page"}, {Key: "ctrl+r", Does: "refresh"}}
	}
	if m.Error != "" {
		hints = []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "esc", Does: "back"}}
	}
	var status string
	urgent := true
	switch {
	case m.Forking:
		status = chrome.DefaultStyles.Busy.Render("forking…")
	case m.Rewinding:
		if m.Summarizing {
			status = chrome.DefaultStyles.Busy.Render("summarizing…")
		} else {
			status = chrome.DefaultStyles.Busy.Render("rewinding…")
		}
	case m.Loading:
		status, urgent = chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Error != "":
		status = chrome.DefaultStyles.Error.Render(m.Error)
	}
	return render(width, hints, status, urgent)
}

func (m *Model) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	lv := m.ListView
	command, subtitle, summary := "/tree", "rewind history", "everything from this message on moves to an archived session"
	empty := "no checkpoints to rewind to"
	if m.ForkOnly {
		command, subtitle, summary = "/fork", "branch history", "this creates a new session with a fresh Python namespace"
		empty = "no checkpoints to branch from"
	}
	switch {
	case m.Loading:
		empty = "loading history…"
	case m.Error != "":
		empty = "could not load history"
	}
	title := chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render(command)
	f := lv.ListFrame(title, chrome.DefaultStyles.Faint.Render(subtitle), m.footer(render, max(1, m.Width)), empty)
	// Without the pane's room, the note still reads as one line.
	if m.Error == "" {
		f.Summary = summary
	}
	return f
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
