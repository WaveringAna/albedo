// Package contextscreen implements the prepared-context inspector.
package contextscreen

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"golang.org/x/text/language"
	"golang.org/x/text/message"
)

// ContextDetail is one section's content, read a page at a time and scrolled
// line by line.
type ContextDetail struct {
	Value       *daemon.ContextPage
	wrappedFrom *daemon.ContextPage
	Error       string
	Section     daemon.ContextSection
	// wrapped is wrappedFrom's content at wrappedWidth, kept because every
	// scroll step reads it and a page can be long.
	wrapped []string
	Page    int
	Scroll  int
	// visible is the body rows the last frame drew; page jumps move by it.
	visible      int
	wrappedWidth int
}

// changePage starts a valid page read and resets the previous page's view.
func (d *ContextDetail) changePage(delta int) bool {
	page := d.Page + delta
	if page < 0 || int64(page) >= d.Section.PageCount {
		return false
	}
	d.Page, d.Value, d.Scroll, d.Error = page, nil, 0, ""
	return true
}

func (d *ContextDetail) loaded(value *daemon.ContextPage, err error) {
	if err != nil {
		d.Error = err.Error()
		return
	}
	d.Value, d.Error = value, ""
}

// rows is the page's content wrapped to width.
func (d *ContextDetail) rows(width int) []string {
	if d.Value == nil {
		return nil
	}
	if d.wrappedFrom != d.Value || d.wrappedWidth != width {
		d.wrapped, d.wrappedWidth, d.wrappedFrom = wrapContextContent(d.Value.Text, width), width, d.Value
	}
	return d.wrapped
}

// scroll moves the content by lines, within the rows the last frame showed.
func (d *ContextDetail) scroll(by int) {
	d.Scroll = min(max(0, d.Scroll+by), max(0, len(d.wrapped)-d.visible))
}

// list is the reader's body at exactly width × height: where the page comes
// from, any warning, then the scrolled rows.
func (d *ContextDetail) list(width, height int) []string {
	sec := d.Section
	head := []string{chrome.DefaultStyles.Faint.Render(fmt.Sprintf("%s · page %d/%d · %s", chrome.Text(sec.Source), d.Page+1, sec.PageCount, contextCount(sec.UTF8Bytes, "byte")))}
	var rows []string
	switch {
	case d.Error != "":
		head = append(head, chrome.DefaultStyles.Error.Render(d.Error))
	case d.Value == nil:
		head = append(head, chrome.DefaultStyles.Faint.Render("loading inspectable prepared content…"))
	default:
		if d.Value.Omitted != nil {
			head = append(head, chrome.DefaultStyles.Warning.Render("omitted: "+*d.Value.Omitted))
		}
		head = append(head, "")
		rows = d.rows(max(1, width-2))
	}
	room := max(0, height-len(head))
	d.visible = room
	d.Scroll = min(d.Scroll, max(0, len(rows)-room))

	out := make([]string, 0, height)
	for _, line := range head {
		out = append(out, "  "+line)
	}
	for _, row := range rows[d.Scroll:min(len(rows), d.Scroll+room)] {
		out = append(out, "  "+row)
	}
	for len(out) < height {
		out = append(out, "")
	}
	return out
}

type DoneMsg struct{}

type contextSnapshotLoadedMsg struct {
	Snapshot *daemon.ContextSnapshot
	Err      error
	Gen      int
}

type contextPageLoadedMsg struct {
	Err       error
	Data      *daemon.ContextPage
	SectionID string
	Page      int
	Gen       int
}

// Model lists the sections of the prepared request beside
// the highlighted section's facts. Enter reads a section's content.
type Model struct {
	screenstate.PageStatus
	widgets.ListView

	Conn      *daemon.Connection
	SessionID string
	Snapshot  *daemon.ContextSnapshot
	Detail    *ContextDetail
}

func New(conn *daemon.Connection, sessionID string) Model {
	return Model{
		Conn:       conn,
		SessionID:  sessionID,
		PageStatus: screenstate.NewPageStatus(true),
		ListView:   widgets.NewListView("find a section"),
	}
}

func (m *Model) SetSize(width, height int) {
	m.PageStatus.SetSize(width, height)
	m.SetListSize(width, height)
}

func (m *Model) Init() tea.Cmd {
	return m.loadSnapshotCmd(m.Generation)
}

// compactionStatusLabel is how the inspector words a compaction status.
func compactionStatusLabel(status daemon.CompactionStatus) string {
	switch status {
	case daemon.CompactionNotConfigured:
		return "not configured"
	case daemon.CompactionNotNeeded:
		return "not needed"
	case daemon.CompactionApplied:
		return "applied"
	case daemon.CompactionUnknown:
		return "state unavailable"
	default:
		return "state unavailable"
	}
}

func (m *Model) loadSnapshotCmd(gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	return func() tea.Msg {
		if conn == nil {
			return contextSnapshotLoadedMsg{Err: errors.New("daemon connection unavailable"), Gen: gen}
		}

		snapshot, err := daemon.GetContextSnapshot(context.Background(), conn, sessionID)
		if err != nil {
			return contextSnapshotLoadedMsg{Err: err, Gen: gen}
		}
		return contextSnapshotLoadedMsg{Snapshot: &snapshot, Gen: gen}
	}
}

func (m *Model) loadPageCmd(sectionID string, page, gen int) tea.Cmd {
	conn, sessionID := m.Conn, m.SessionID
	var snapshotID string
	if m.Snapshot != nil {
		snapshotID = m.Snapshot.SnapshotID
	}
	return func() tea.Msg {
		if conn == nil {
			return contextPageLoadedMsg{SectionID: sectionID, Page: page, Err: errors.New("daemon connection unavailable"), Gen: gen}
		}
		data, err := daemon.GetContextPage(context.Background(), conn, sessionID, snapshotID, sectionID, int64(page))
		if err != nil {
			return contextPageLoadedMsg{SectionID: sectionID, Page: page, Err: err, Gen: gen}
		}
		return contextPageLoadedMsg{SectionID: sectionID, Page: page, Data: &data, Gen: gen}
	}
}

// current is the section under the cursor.
func (m *Model) current() (daemon.ContextSection, bool) {
	row, ok := m.HighlightedListRow()
	if !ok || m.Snapshot == nil {
		return daemon.ContextSection{}, false
	}
	i := slices.IndexFunc(m.Snapshot.Sections, func(sec daemon.ContextSection) bool { return sec.ID == row.Key })
	if i < 0 {
		return daemon.ContextSection{}, false
	}
	return m.Snapshot.Sections[i], true
}

func (m *Model) setSections() {
	var rows []widgets.ListRow
	if m.Snapshot != nil {
		rows = make([]widgets.ListRow, len(m.Snapshot.Sections))
		for i, sec := range m.Snapshot.Sections {
			rows[i] = sectionEntry(i, sec)
		}
	}
	m.SetRows(rows)
}

func sectionEntry(i int, sec daemon.ContextSection) widgets.ListRow {
	tag := chrome.DefaultStyles.Faint.Render("no content")
	if sec.PageCount > 0 {
		tag = chrome.DefaultStyles.Muted.Render(contextCount(sec.PageCount, "page"))
	}
	return widgets.ListRow{
		Key:    sec.ID,
		Lead:   chrome.DefaultStyles.Faint.Render(fmt.Sprintf("%d.", i+1)),
		Name:   sec.Label,
		Desc:   chrome.Text(sec.Source),
		Tag:    tag,
		Search: []string{sec.Kind, sec.Preview.Text},
		Detail: func(width int) []string { return sectionDetails(sec, width) },
	}
}

// sectionDetails is the pane: where a section comes from, how much of it
// there is, and its preview.
func sectionDetails(sec daemon.ContextSection, width int) []string {
	pages := "content unavailable"
	if sec.PageCount > 0 {
		pages = contextCount(sec.PageCount, "page")
	}
	lines := widgets.PaneTitle(sec.Label, "", width)
	lines = append(lines, widgets.FactRows("source", chrome.Text(sec.Source), width)...)
	lines = append(lines, widgets.FactRows("items", contextCount(sec.ItemCount, "item"), width)...)
	lines = append(lines, widgets.FactRows("bytes", contextCount(sec.UTF8Bytes, "measured byte"), width)...)
	lines = append(lines, widgets.FactRows("pages", pages, width)...)
	if sec.Preview.Text != "" {
		lines = append(lines, "")
		lines = append(lines, widgets.FactRows("preview", sec.Preview.Text, width)...)
	}
	lines = append(lines, "")
	return append(lines, widgets.PaneNote("enter reads this section a page at a time", width)...)
}

// requestFacts is the prepared request's standing, drawn above the sections
// so it reads without opening one.
func (m *Model) requestFacts(width int) []string {
	snap := m.Snapshot
	if snap == nil {
		return nil
	}
	if snap.State == "pending" {
		value := "not prepared for this running session yet"
		if snap.Reason != "" {
			value += ". " + snap.Reason
		}
		return widgets.FactRows("request", value, width)
	}
	label := snap.Model
	if snap.Provider != "" {
		label = snap.Provider + " · " + snap.Model
	}
	if snap.Protocol != "" {
		label += " · " + snap.Protocol
	}
	window := "not reported"
	if snap.ContextWindowTokens != nil {
		window = contextCount(*snap.ContextWindowTokens, "token") + " (configured)"
	}
	compaction := snap.Compaction
	lines := widgets.FactRows("model", label, width)
	lines = append(lines, widgets.FactRows("window", window, width)...)
	strategy := cmp.Or(compaction.Strategy, "none")
	strategy += " · " + compactionStatusLabel(compaction.Status)
	lines = append(lines, widgets.FactRows("compact", strategy, width)...)
	if compaction.TriggerTokens != nil {
		lines = append(lines, widgets.FactRows("trigger", "compacts at "+contextCount(*compaction.TriggerTokens, "token"), width)...)
	}
	if compaction.Size != nil {
		lines = append(lines, sizeFacts(*compaction.Size, width)...)
	}
	if compaction.ProviderInputTokens != nil {
		measured := contextCount(*compaction.ProviderInputTokens, "token") + " from provider"
		if compaction.ProviderCachedInputTokens != nil {
			measured += " · " + contextCount(*compaction.ProviderCachedInputTokens, "cached token")
		}
		lines = append(lines, widgets.FactRows("input", measured, width)...)
	}
	return lines
}

// sizeFacts shows a request's size by what is behind it: the part a provider
// measured, and the part albedo estimated, labelled as an estimate with the
// correction it used. One part reads on a single row; two read as their sum
// and then each.
func sizeFacts(size daemon.Size, width int) []string {
	measured, estimated := "", ""
	if m := size.Measured; m != nil {
		measured = contextCount(m.Tokens, "token") + " from the provider's reported usage"
		if m.Source == daemon.SizeCounted {
			measured = contextCount(m.Tokens, "token") + " counted by the provider"
		}
	}
	if e := size.Estimated; e != nil {
		estimated = contextCount(e.Tokens, "token") + " estimated"
		if e.Correction != nil {
			estimated += " · " + correctionText(*e.Correction)
		}
	}
	switch {
	case measured != "" && estimated != "":
		lines := widgets.FactRows("size", contextCount(size.Tokens, "token"), width)
		lines = append(lines, widgets.FactRows("measured", measured, width)...)
		return append(lines, widgets.FactRows("estimated", estimated, width)...)
	case measured != "":
		return widgets.FactRows("size", measured, width)
	case estimated != "":
		return widgets.FactRows("size", estimated, width)
	}
	return widgets.FactRows("size", contextCount(size.Tokens, "token"), width)
}

// correctionText says how an estimate was corrected towards what providers
// reported for the route.
func correctionText(c daemon.SizeCorrection) string {
	factor := fmt.Sprintf("×%d.%02d", c.PerMille/1000, c.PerMille%1000/10)
	if c.State == daemon.SizeCalibrated {
		return "corrected " + factor + " from reported usage"
	}
	reports := int64(0)
	if c.Reports != nil {
		reports = *c.Reports
	}
	return "provisional correction " + factor + " after " + contextCount(reports, "report")
}

// emptyText says why there are no section rows.
func (m *Model) emptyText() string {
	switch {
	case m.Loading && m.Snapshot == nil:
		return "loading prepared request snapshot…"
	case m.Snapshot == nil:
		return "no prepared request to inspect"
	case m.Snapshot.State == "pending":
		return "sections appear once a request is prepared"
	}
	return "the prepared request contains no inspectable sections"
}

// list draws the request's standing above the sections, then the sections,
// at exactly width × height.
func (m *Model) list(width, height int, page terminalui.Page) []string {
	head := m.requestFacts(width - 2)
	// The note and the facts give up their rows, in that order, to the
	// sections when the list is short, as it is with the pane stacked below.
	if height >= len(head)+8 {
		head = append(head, widgets.PaneNote("read-only", width-2)...)
		head = append(head, "")
	} else if height < len(head)+4 {
		head = nil
	}
	for i := range head {
		head[i] = chrome.Fit("  "+head[i], width)
	}
	page.Pick.Offset = len(head)
	return append(head, page.List(width, max(1, height-len(head)))...)
}

func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}, {Key: "enter", Does: "inspect"}, {Key: "ctrl+r", Does: "refresh"}, {Key: "esc", Does: "back"}}
	var status string
	urgent := true
	switch {
	case m.Error != "":
		status = chrome.DefaultStyles.Error.Render(m.Error)
	case m.Loading:
		status, urgent = chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Snapshot != nil:
		status, urgent = chrome.DefaultStyles.Faint.Render(widgets.Counted(len(m.Snapshot.Sections), "section")), false
	}
	return render(width, hints, status, urgent)
}

// readerFooter is the footer while a section's content is open.
func readerFooter(render chrome.FooterRenderer, width int) string {
	return render(width, []chrome.Hint{{Key: chrome.VerticalKeys, Does: "scroll"}, {Key: chrome.PageKeys, Does: "jump"}, {Key: chrome.HorizontalKeys, Does: "page"}, {Key: "esc", Does: "back"}}, "", false)
}

func (m *Model) Update(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case contextSnapshotLoadedMsg:
		if !m.Settle(msg.Gen, msg.Err, &m.Loading) {
			return *m, nil
		}
		m.Snapshot, m.Error = msg.Snapshot, ""
		m.setSections()
		return *m, nil

	case contextPageLoadedMsg:
		if msg.Gen != m.Generation || m.Detail == nil || m.Detail.Section.ID != msg.SectionID || m.Detail.Page != msg.Page {
			return *m, nil
		}
		m.Detail.loaded(msg.Data, msg.Err)
		return *m, nil

	case tea.KeyPressMsg:
		if m.Detail != nil {
			return m.readerKey(msg)
		}
		return m.sectionsKey(msg)
	}
	cmd := m.UpdateList(msg)
	return *m, cmd
}

// readerKey scrolls and pages through a section's content; esc returns to
// the sections.
func (m *Model) readerKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	d := m.Detail
	switch msg.String() {
	case "esc", "ctrl+c", "ctrl+d":
		m.Detail = nil
		m.Generation = screenstate.NextGeneration()
	case "up":
		d.scroll(-1)
	case "down":
		d.scroll(1)
	case "pgup":
		d.scroll(-max(1, d.visible))
	case "pgdown":
		d.scroll(max(1, d.visible))
	case "left", "right":
		delta := -1
		if msg.String() == "right" {
			delta = 1
		}
		if d.changePage(delta) {
			m.Generation = screenstate.NextGeneration()
			return *m, m.loadPageCmd(d.Section.ID, d.Page, m.Generation)
		}
	}
	return *m, nil
}

func (m *Model) sectionsKey(msg tea.KeyPressMsg) (Model, tea.Cmd) {
	switch msg.String() {
	case "esc", "ctrl+c", "ctrl+d":
		return *m, func() tea.Msg { return DoneMsg{} }
	case "enter":
		if sec, ok := m.current(); ok && sec.PageCount > 0 {
			m.Detail = &ContextDetail{Section: sec}
			m.Generation = screenstate.NextGeneration()
			return *m, m.loadPageCmd(sec.ID, 0, m.Generation)
		}
		return *m, nil
	case "ctrl+r":
		m.Loading, m.Snapshot, m.Error = true, nil, ""
		m.setSections()
		m.Generation = screenstate.NextGeneration()
		return *m, m.loadSnapshotCmd(m.Generation)
	}
	cmd := m.UpdateList(msg)
	return *m, cmd
}

func wrapContextContent(content string, width int) []string {
	if width <= 1 {
		width = 76
	}
	return strings.Split(ansi.Wrap(chrome.PlainText(content), width, " "), "\n")
}

var englishPrinter = message.NewPrinter(language.English)

func contextCount[N int | int64](n N, unit string) string {
	if n != 1 {
		unit += "s"
	}
	return englishPrinter.Sprintf("%d", n) + " " + unit
}

// reader is the section's content as a list with no filter and no pane.
func (m *Model) reader(render chrome.FooterRenderer) terminalui.Page {
	title := chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/context")
	return terminalui.Page{
		Title:  title,
		Meta:   chrome.DefaultStyles.Faint.Render(chrome.SingleLine(m.Detail.Section.Label)),
		List:   m.Detail.list,
		Footer: readerFooter(render, max(1, m.Width)),
	}
}

func (m *Model) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	if m.Detail != nil {
		return m.reader(render)
	}
	title := chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/context")
	f := m.ListFrame(title, chrome.DefaultStyles.Faint.Render("prepared request"), m.footer(render, max(1, m.Width)), m.emptyText())
	base := f
	f.List = func(w, h int) []string { return m.list(w, h, base) }
	return f
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	if m.Detail != nil {
		return readerFooter(render, width)
	}
	return m.footer(render, width)
}
