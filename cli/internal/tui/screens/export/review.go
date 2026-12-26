package export

import (
	"context"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"

	"charm.land/bubbles/v2/textinput"
	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/archive"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/tui/screens/screenstate"
)

// view is one opened export and what the screen holds of its copy.
type view struct {
	path     *textinput.Model
	transfer *transfer
	saved    *daemon.ArchiveDownload
	// reviewed is the archive sha256 the pages belong to; a read that
	// reports another starts the review over.
	reviewed string
	// target is where the archive is being saved.
	target string
	// pages are the preview pages held, consecutive from page first.
	// cursors[i] reads page i+1 and grows as paging forward learns them.
	pages   []previewPage
	cursors []string
	// lines are the pages wrapped to width; nil asks for wrapping again.
	lines  []previewLine
	export daemon.TraceExport
	first  int
	// top is the first line drawn, in a window width by room.
	top, width, room int
	gen              int
	// fetching is the page being read, or -1. toEnd keeps paging forward
	// until the last page.
	fetching int
	toEnd    bool
}

// previewPage is one page of the redacted copy and the cursor after it.
type previewPage struct {
	next string
	rows []daemon.ExportPreviewLine
}

// previewLine is one line on screen and the row of the copy it is from.
type previewLine struct {
	text   string
	row    int64
	marked bool
}

// windowPages bounds the pages held at once; a page is at most 200 rows and
// 1 MiB.
const windowPages = 4

// transfer is an archive being saved; its goroutine writes the counts and
// the screen reads them on its ticks.
type transfer struct {
	cancel      context.CancelFunc
	done, total atomic.Int64
}

type (
	readMsg struct {
		Err    error
		Export daemon.TraceExport
		Gen    int
	}
	previewMsg struct {
		Err   error
		Page  daemon.ExportPreview
		Gen   int
		Index int
	}
	savedMsg struct {
		Err    error
		Result daemon.ArchiveDownload
		Gen    int
	}
)

func newView(export daemon.TraceExport) *view {
	return &view{export: export, gen: screenstate.NextGeneration(), fetching: -1, width: 80, room: 16}
}

func (v *view) readable() bool { return v.export.State == "review" || v.export.State == "ready" }

// openExport follows an export that runs, or shows its redacted copy.
func (m *Model) openExport(export daemon.TraceExport) tea.Cmd {
	m.Close()
	m.open = newView(export)
	return m.readCmd(m.open)
}

// readCmd reads the open export again, with the validator approval needs.
func (m *Model) readCmd(v *view) tea.Cmd {
	conn, id, gen := m.Conn, v.export.ID, v.gen
	return func() tea.Msg {
		if conn == nil {
			return readMsg{Gen: gen, Err: errors.New(screenstate.Unreachable)}
		}
		export, err := daemon.GetTraceExport(context.Background(), conn, id)
		return readMsg{Gen: gen, Export: export, Err: err}
	}
}

func (m *Model) read(msg readMsg) tea.Cmd {
	v := m.open
	if v == nil || msg.Gen != v.gen {
		return nil
	}
	if msg.Err != nil {
		m.Error, m.readFailed = failure(msg.Err), true
		if running(v.export) {
			return m.poll(pollEvery)
		}
		return nil
	}
	if m.readFailed {
		m.Error, m.readFailed = "", false
	}
	return m.adopt(msg.Export)
}

// adopt takes a newer read of the open export: it keeps following one that
// runs, and starts the preview once there is a copy. A copy with another
// sha256 than the one under review is reviewed from the start.
func (m *Model) adopt(export daemon.TraceExport) tea.Cmd {
	v := m.open
	v.export = export
	if i := slices.IndexFunc(m.Exports, func(e daemon.TraceExport) bool { return e.ID == export.ID }); i >= 0 {
		m.Exports[i] = export
	} else {
		m.Exports = slices.Insert(m.Exports, 0, export)
	}
	m.setRows()
	if running(export) {
		return m.poll(pollEvery)
	}
	if !v.readable() || v.reviewed == export.ArchiveSHA256 {
		return nil
	}
	if v.reviewed != "" {
		m.Error = changedCopy
		v = newView(export)
		m.open = v
	}
	v.reviewed = export.ArchiveSHA256
	return m.fetch(v, 0)
}

// more reports a page after the ones held.
func (v *view) more() bool { return len(v.pages) == 0 || v.pages[len(v.pages)-1].next != "" }

// fetch reads one page, which must sit beside the ones held.
func (m *Model) fetch(v *view, index int) tea.Cmd {
	held := index >= v.first && index < v.first+len(v.pages)
	if v.fetching >= 0 || index < 0 || index > len(v.cursors) || held {
		return nil
	}
	cursor := ""
	if index > 0 {
		cursor = v.cursors[index-1]
	}
	v.fetching = index
	conn, id, gen := m.Conn, v.export.ID, v.gen
	return func() tea.Msg {
		if conn == nil {
			return previewMsg{Gen: gen, Index: index, Err: errors.New(screenstate.Unreachable)}
		}
		page, err := daemon.GetTraceExportPreview(context.Background(), conn, id, cursor)
		return previewMsg{Gen: gen, Index: index, Page: page, Err: err}
	}
}

// previewed puts a page beside the ones held and drops the farthest once
// there are too many, keeping the lines on screen where they were.
func (m *Model) previewed(msg previewMsg) tea.Cmd {
	v := m.open
	if v == nil || msg.Gen != v.gen || msg.Index != v.fetching {
		return nil
	}
	v.fetching = -1
	if msg.Err != nil {
		m.Error, v.toEnd = failure(msg.Err), false
		return nil
	}
	page := previewPage{rows: msg.Page.Lines, next: msg.Page.Next}
	if len(v.pages) > 0 && msg.Index < v.first {
		v.prepend(page)
	} else {
		v.append(page, msg.Index)
	}
	if v.toEnd {
		if v.more() {
			return m.fetch(v, v.first+len(v.pages))
		}
		v.toEnd, v.top = false, math.MaxInt
	}
	v.settle()
	return m.fill()
}

func (v *view) append(page previewPage, index int) {
	if len(v.pages) == 0 {
		v.first = index
	}
	v.pages = append(v.pages, page)
	if index == len(v.cursors) && page.next != "" {
		v.cursors = append(v.cursors, page.next)
	}
	if len(v.pages) > windowPages {
		v.top -= len(wrapRows(v.pages[0].rows, v.width))
		v.pages, v.first = v.pages[1:], v.first+1
	}
	v.lines = nil
}

func (v *view) prepend(page previewPage) {
	v.pages, v.first = slices.Insert(v.pages, 0, page), v.first-1
	v.top += len(wrapRows(page.rows, v.width))
	if len(v.pages) > windowPages {
		v.pages = v.pages[:len(v.pages)-1]
	}
	v.lines = nil
}

// wrapped is every line held, kept until the width or the pages change.
func (v *view) wrapped() []previewLine {
	if v.lines == nil {
		v.lines = []previewLine{}
		for _, page := range v.pages {
			v.lines = append(v.lines, wrapRows(page.rows, v.width)...)
		}
	}
	return v.lines
}

// settle keeps the window drawn inside the lines held.
func (v *view) settle() { v.top = max(0, min(v.top, len(v.wrapped())-v.room)) }

// fill reads the page past whichever end of the lines held is near.
func (m *Model) fill() tea.Cmd {
	v := m.open
	switch {
	case v.more() && v.top+2*v.room >= len(v.wrapped()):
		return m.fetch(v, v.first+len(v.pages))
	case v.first > 0 && v.top < v.room:
		return m.fetch(v, v.first-1)
	}
	return nil
}

// openKey routes a key inside an opened export.
func (m *Model) openKey(msg tea.KeyPressMsg) tea.Cmd {
	v, key := m.open, msg.String()
	leaving := key == "esc" || key == "ctrl+c"
	switch {
	case v.transfer != nil:
		if leaving {
			v.transfer.cancel()
		}
		return nil
	case v.path != nil:
		return m.pathKey(msg)
	case leaving:
		m.open, m.Error, m.Notice = nil, "", ""
		return m.reload(true)
	case m.Saving:
		return nil
	case key == "ctrl+r":
		m.Error = ""
		return tea.Batch(m.readCmd(v), m.retryPreview())
	case key == "ctrl+d":
		m.askDrop(v.export.ID)
		return nil
	case key == "enter":
		return m.proceed()
	case v.readable():
		return m.scroll(key)
	}
	return nil
}

// retryPreview reads the first page again when it never arrived.
func (m *Model) retryPreview() tea.Cmd {
	if !m.open.readable() || len(m.open.pages) > 0 {
		return nil
	}
	return m.fetch(m.open, 0)
}

// proceed is enter: the next step of the opened export.
func (m *Model) proceed() tea.Cmd {
	v := m.open
	switch v.export.State {
	case "failed", "cancelled":
		return m.start(v.export.Scope)
	case "ready":
		return m.askPath()
	case "review":
		switch {
		case len(v.pages) == 0:
			m.Error = "The copy has not loaded yet · ctrl+r reads it again."
		case v.export.ETag == "":
			return m.readCmd(v)
		default:
			m.Error, m.Notice = "", ""
			m.confirm.Ask(askApprove, v.export.ID, "approve and save", "Have you checked this copy? The model can miss things, and only you know what is safe to share.")
		}
	}
	return nil
}

// scroll moves through the copy and reads the page beyond as an end nears.
func (m *Model) scroll(key string) tea.Cmd {
	v := m.open
	page := max(1, v.room-1)
	switch key {
	case "up", "ctrl+p":
		v.top--
	case "down", "ctrl+n":
		v.top++
	case "pgup":
		v.top -= page
	case "pgdown", "space":
		v.top += page
	case "tab":
		v.nextMarked()
	case "shift+tab":
		v.previousMarked()
	case "home", "ctrl+home":
		v.top = 0
		if v.first > 0 {
			v.pages, v.first, v.lines = nil, 0, nil
			return m.fetch(v, 0)
		}
	case "end", "ctrl+end":
		v.top = math.MaxInt
		if v.more() {
			v.toEnd = true
			return m.fetch(v, v.first+len(v.pages))
		}
	default:
		return nil
	}
	v.settle()
	return m.fill()
}

// nextMarked puts the next line with a redaction at the top, or the end of
// what is held when there is none, which reads on.
func (v *view) nextMarked() {
	lines := v.wrapped()
	for i := v.top + 1; i < len(lines); i++ {
		if lines[i].marked {
			v.top = i
			return
		}
	}
	v.top = len(lines)
}

func (v *view) previousMarked() {
	lines := v.wrapped()
	for i := min(v.top, len(lines)) - 1; i >= 0; i-- {
		if lines[i].marked {
			v.top = i
			return
		}
	}
	v.top = 0
}

// approve sends the approval for the copy that was reviewed, then asks where
// to save the archive.
func (m *Model) approve() tea.Cmd {
	if m.open.export.ArchiveSHA256 != m.open.reviewed {
		m.Error = changedCopy
		return nil
	}
	id, etag := m.open.export.ID, m.open.export.ETag
	return m.begin(func(ctx context.Context, conn *daemon.Connection) changedMsg {
		export, err := daemon.ApproveTraceExport(ctx, conn, id, etag)
		if err != nil {
			return changedMsg{Err: err}
		}
		return changedMsg{Open: &export, Approved: true}
	})
}

// askPath asks where to save the archive.
func (m *Model) askPath() tea.Cmd {
	m.Error, m.Notice = "", ""
	path, focus := newPath(defaultPath(m.open.export.ID), m.Width)
	m.open.path = path
	return focus
}

// defaultPath is in the Downloads folder when there is one.
func defaultPath(id string) string {
	name := "albedo-trace-" + id + ".zip"
	home, err := os.UserHomeDir()
	if err != nil {
		return name
	}
	if info, err := os.Stat(filepath.Join(home, "Downloads")); err == nil && info.IsDir() {
		return filepath.Join("~", "Downloads", name)
	}
	return filepath.Join("~", name)
}

func (m *Model) pathKey(msg tea.KeyPressMsg) tea.Cmd {
	v := m.open
	switch msg.String() {
	case "esc", "ctrl+c":
		v.path, m.Error = nil, ""
		return nil
	case "enter":
		path, exists, err := archive.Path(strings.TrimSpace(v.path.Value()))
		switch {
		case err != nil:
			m.Error = err.Error()
			return nil
		case exists:
			m.Error = ""
			m.confirm.Ask(askReplace, path, "replace", "There is already a file at "+chrome.HomePath(path)+". Replace it?")
			return nil
		}
		return m.save(path, false)
	}
	var cmd tea.Cmd
	*v.path, cmd = v.path.Update(msg)
	return cmd
}

// save streams the archive to path; the screen shows it on its ticks and esc
// stops it.
func (m *Model) save(path string, replace bool) tea.Cmd {
	v := m.open
	ctx, cancel := context.WithCancel(context.Background())
	moving := &transfer{cancel: cancel}
	moving.total.Store(v.export.ArchiveBytes)
	v.transfer, v.path, v.target, v.saved = moving, nil, path, nil
	m.Error, m.Notice = "", ""
	conn, export, gen := m.Conn, v.export, v.gen
	run := func() tea.Msg {
		defer cancel()
		if conn == nil {
			return savedMsg{Gen: gen, Err: errors.New(screenstate.Unreachable)}
		}
		result, err := daemon.DownloadTraceExport(ctx, conn, export, path, replace, func(done, total int64) {
			moving.done.Store(done)
			moving.total.Store(total)
		})
		return savedMsg{Gen: gen, Result: result, Err: err}
	}
	return tea.Batch(run, m.poll(transferEvery))
}

func (m *Model) saved(msg savedMsg) {
	v := m.open
	if v == nil || msg.Gen != v.gen {
		return
	}
	v.transfer = nil
	switch {
	case errors.Is(msg.Err, context.Canceled):
		m.Notice = "Stopped; nothing was saved."
	case errors.Is(msg.Err, archive.ErrExists):
		m.Error = "A file appeared at " + chrome.HomePath(v.target) + " meanwhile, so nothing was saved."
	case msg.Err != nil:
		m.Error = "Nothing was saved: " + failure(msg.Err)
	default:
		v.saved = &msg.Result
		m.Notice = fmt.Sprintf("Saved %s. Nothing was uploaded.", size(msg.Result.Bytes))
	}
}
