package export

import (
	"cmp"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"slices"
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/screens/screenstate"
)

// machine is where the model runs, wherever this terminal is.
const machine = "the machine albedo runs on"

const (
	notRunnable = "This albedo build can't run local models, so it can't export yet."
	changedCopy = "The redacted copy changed; check it again from the start."
)

// Page draws the list beside the highlighted row's detail, or the opened
// export in the list's place.
func (m *Model) Page() terminalui.Page { return m.PageWithFooter(chrome.FooterLine) }

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	title := chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/export")
	right := ""
	if m.open != nil {
		right = chrome.DefaultStyles.Faint.Render(m.place())
	}
	frame := m.ListFrame(title, right, m.footer(render, max(1, m.Width)), "")
	switch {
	case m.open != nil:
		frame.Filter, frame.Detail, frame.Pick, frame.List = "", nil, nil, m.openRows
	case !m.Loaded:
		frame.Filter, frame.Detail = "", nil
		frame.List = func(int, int) []string {
			text := "  exports did not load · ctrl+r retries"
			if m.Loading {
				text = "  looking for the model…"
			}
			return []string{chrome.DefaultStyles.Faint.Render(text)}
		}
	}
	return frame
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}

// setRows lists what can be exported, this session's exports, and the model,
// keeping the cursor on its row.
func (m *Model) setRows() {
	rows := []widgets.ListRow{
		m.newRow(wholeSession, "session"),
		m.newRow(latestTurn, "turn"),
	}
	for _, e := range m.Exports {
		rows = append(rows, widgets.ListRow{
			Key: e.ID, Section: "exports of this session", Name: scopeName(e.Scope),
			Desc: started(e), Tag: tag(e), Faint: e.State == "cancelled", Search: []string{e.State},
			Detail: func(width int) []string { return exportDetails(e, width) },
		})
	}
	state := "not downloaded"
	switch {
	case !m.Local.Runnable:
		state = "can't run on this build"
	case m.Local.BytesMissing == 0:
		state = size(m.Local.BytesTotal)
	case m.Local.BytesMissing < m.Local.BytesTotal:
		state = size(m.Local.BytesTotal-m.Local.BytesMissing) + " of " + size(m.Local.BytesTotal)
	}
	m.SetRows(append(rows, widgets.ListRow{
		Key: localModel, Section: "local model", Name: "secrets model", Desc: state, Detail: m.modelDetails,
	}))
}

func (m *Model) newRow(key, scope string) widgets.ListRow {
	return widgets.ListRow{
		Key: key, Section: "export", Name: scopeName(scope), Desc: reach(scope),
		Detail: func(width int) []string { return m.newDetails(scope, width) },
	}
}

func scopeName(scope string) string {
	if scope == "turn" {
		return "latest turn"
	}
	return "whole session"
}

func reach(scope string) string {
	if scope == "turn" {
		return "from your last message on"
	}
	return "every message, thought and tool call"
}

func started(e daemon.TraceExport) string { return e.CreatedAt.Local().Format("Jan 2 15:04") }

func tag(e daemon.TraceExport) string {
	switch e.State {
	case "running":
		return chrome.DefaultStyles.Busy.Render(strings.TrimSpace("running " + percent(e.Done, e.Total)))
	case "review":
		return chrome.DefaultStyles.Warning.Render("to check")
	case "ready":
		return chrome.DefaultStyles.Success.Render("approved")
	case "failed":
		return chrome.DefaultStyles.Error.Render("stopped")
	}
	return chrome.DefaultStyles.Faint.Render("cancelled")
}

// startVerb is what enter does on a new export, with what it downloads.
func (m *Model) startVerb() string {
	switch missing := m.Local.BytesMissing; {
	case slices.ContainsFunc(m.Exports, running):
		return "open the running export"
	case missing == 0:
		return "redact and preview"
	case missing < m.Local.BytesTotal:
		return "finish download and redact · " + size(missing)
	default:
		return "download model and redact · " + size(missing)
	}
}

func (m *Model) newDetails(scope string, width int) []string {
	lines := widgets.PaneTitle("export the "+scopeName(scope), reach(scope), width)
	if !m.Local.Runnable {
		return append(lines, widgets.PaneNote(notRunnable, width)...)
	}
	lines = append(lines, widgets.PaneNote("A small model finds secrets and personal details on "+machine+". Your session is not sent anywhere.", width)...)
	lines = append(lines, "")
	switch local := m.Local; {
	case local.BytesMissing == local.BytesTotal:
		lines = append(lines, widgets.PaneNote("The model downloads once, from Hugging Face: "+size(local.BytesTotal)+".", width)...)
	case local.BytesMissing > 0:
		lines = append(lines, widgets.PaneNote(size(local.BytesTotal-local.BytesMissing)+" of the model's "+size(local.BytesTotal)+" is already here; the download goes on from there.", width)...)
	case chrome.Text(local.Owner) == "hugging_face":
		lines = append(lines, widgets.PaneNote("It uses the model already in your Hugging Face cache.", width)...)
	}
	return append(lines, widgets.PaneNote("You check the redacted copy before anything is saved.", width)...)
}

func (m *Model) modelDetails(width int) []string {
	lines := widgets.PaneTitle("secrets model", "finds secrets and personal details", width)
	lines = append(lines, widgets.FactRows("runs on", machine, width)...)
	lines = append(lines, widgets.FactRows("size", size(m.Local.BytesTotal), width)...)
	where := "not downloaded; the first export gets it"
	switch {
	case chrome.Text(m.Local.Owner) == "hugging_face":
		where = "in your Hugging Face cache"
	case m.Local.BytesMissing == 0:
		where = "downloaded by albedo"
	case m.Local.BytesMissing < m.Local.BytesTotal:
		where = "partly downloaded; the next export finishes it"
	}
	return append(lines, widgets.FactRows("files", where, width)...)
}

func exportDetails(e daemon.TraceExport, width int) []string {
	lines := widgets.PaneTitle(scopeName(e.Scope), "started "+started(e), width)
	switch e.State {
	case "running":
		return append(lines, widgets.PaneNote(phase(e)+" · "+progress(e), width)...)
	case "failed":
		return append(lines, widgets.PaneNote(problem(e), width)...)
	case "cancelled":
		return append(lines, widgets.PaneNote("This export was cancelled.", width)...)
	}
	lines = append(lines, widgets.FactRows("redacted", cmp.Or(found(e.Categories), "nothing"), width)...)
	if left := leftOut(e); left != "" {
		lines = append(lines, widgets.FactRows("left out", left, width)...)
	}
	return append(lines, widgets.FactRows("file", size(e.ArchiveBytes)+" zip", width)...)
}

// leftOut is "12 encrypted thoughts, 1 image".
func leftOut(e daemon.TraceExport) string {
	parts := make([]string, len(e.Omissions))
	for i, c := range e.Omissions {
		parts[i] = widgets.Counted(int(c.Count), cmp.Or(omissions[c.Kind], c.Kind))
	}
	return strings.Join(parts, ", ")
}

// found is "email 2, name 1".
func found(all []protocol.ExportCategoryCount) string {
	parts := make([]string, len(all))
	for i, c := range all {
		parts[i] = fmt.Sprintf("%s %d", cmp.Or(categories[c.Category], strings.ReplaceAll(c.Category, "_", " ")), c.Count)
	}
	return strings.Join(parts, ", ")
}

func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	if m.confirm.Asking() {
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	status, urgent := m.status()
	if m.open != nil {
		return render(width, m.openHints(), status, urgent)
	}
	return render(width, m.listHints(), status, urgent)
}

func (m *Model) status() (string, bool) {
	switch {
	case m.Error != "":
		return chrome.DefaultStyles.Error.Render(m.Error), true
	case m.Saving:
		return chrome.DefaultStyles.Busy.Render("working…"), false
	case m.Loading && m.Loaded:
		return chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Notice != "":
		return chrome.DefaultStyles.Success.Render(m.Notice), true
	}
	return "", false
}

func (m *Model) listHints() []chrome.Hint {
	back := chrome.Hint{Key: "esc", Does: "back"}
	if !m.Loaded {
		return []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, back}
	}
	var hints []chrome.Hint
	row, _ := m.HighlightedListRow()
	switch row.Key {
	case "":
	case wholeSession, latestTurn:
		if m.Local.Runnable {
			hints = append(hints, chrome.Hint{Key: "enter", Does: m.startVerb()})
		}
	case localModel:
		if m.removable() {
			hints = append(hints, chrome.Hint{Key: "ctrl+d", Does: "remove"})
		}
	default:
		e, _ := m.export(row.Key)
		hints = append(hints, chrome.Hint{Key: "enter", Does: "open"}, chrome.Hint{Key: "ctrl+d", Does: dropVerb(e)})
	}
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, back)
}

func dropVerb(e daemon.TraceExport) string {
	if running(e) {
		return "cancel export"
	}
	return "delete"
}

func (m *Model) openHints() []chrome.Hint {
	v := m.open
	drop := chrome.Hint{Key: "ctrl+d", Does: dropVerb(v.export)}
	back := chrome.Hint{Key: "esc", Does: "back"}
	scroll := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "scroll"}, {Key: chrome.TabKeys, Does: "next redaction"}}
	switch {
	case v.transfer != nil:
		return []chrome.Hint{{Key: "esc", Does: "stop"}}
	case v.path != nil:
		return []chrome.Hint{{Key: "enter", Does: "save"}, {Key: "esc", Does: "cancel"}}
	case running(v.export):
		return []chrome.Hint{{Key: "esc", Does: "hide"}, drop}
	case v.export.State == "review":
		return append(append([]chrome.Hint{{Key: "enter", Does: "approve and save"}}, scroll...), drop, back)
	case v.export.State == "ready":
		return append(append([]chrome.Hint{{Key: "enter", Does: "save"}}, scroll...), drop, back)
	}
	again := "try again"
	if v.export.ErrorCode == "download_stopped" {
		again = "resume"
	}
	return []chrome.Hint{{Key: "enter", Does: again}, drop, back}
}

// place is what is open and how far down its copy the screen is.
func (m *Model) place() string {
	v := m.open
	name := scopeName(v.export.Scope)
	lines := v.wrapped()
	if !v.readable() || len(lines) == 0 {
		return name
	}
	top := max(0, min(v.top, len(lines)-1))
	last := min(len(lines), top+v.room) - 1
	return fmt.Sprintf("%s · rows %d–%d of %d", name, lines[top].row, lines[last].row, v.export.Lines)
}

// openRows is the opened export: what it is doing, or its copy under a
// header. Drawing fixes the size the copy is wrapped and scrolled in.
func (m *Model) openRows(width, height int) []string {
	v := m.open
	if !v.readable() {
		return m.stateRows(width)
	}
	header := m.reviewHeader(width)
	if v.width != width {
		v.width, v.lines = width, nil
	}
	v.room = max(1, height-len(header))
	v.settle()
	lines := v.wrapped()
	if len(lines) == 0 {
		text := "  the copy did not load · ctrl+r retries"
		if v.fetching >= 0 {
			text = "  reading the copy…"
		} else if len(v.pages) > 0 {
			text = "  this copy is empty"
		}
		return append(header, chrome.DefaultStyles.Faint.Render(text))
	}
	for _, line := range lines[v.top:min(len(lines), v.top+v.room)] {
		header = append(header, line.text)
	}
	return header
}

func (m *Model) stateRows(width int) []string {
	e := m.open.export
	quiet := chrome.DefaultStyles.Faint
	switch e.State {
	case "running":
		rows := append([]string{""}, widgets.GuideText(width, chrome.DefaultStyles.Bold, phase(e))...)
		rows = append(rows, "  "+bar(e.Done, e.Total, min(48, width-4)))
		rows = append(rows, widgets.GuideText(width, quiet, cmp.Or(progress(e), " "))...)
		rows = append(rows, "")
		return append(rows, widgets.GuideText(width, quiet, "You can hide this and keep working. The copy waits here for you to check.")...)
	case "failed":
		rows := append([]string{""}, widgets.GuideText(width, lipgloss.NewStyle(), problem(e))...)
		return append(rows, widgets.GuideText(width, quiet, "Your session is unchanged.")...)
	}
	rows := append([]string{""}, widgets.GuideText(width, chrome.DefaultStyles.Bold, "This export was cancelled.")...)
	return append(rows, widgets.GuideText(width, quiet, "Your session is unchanged.")...)
}

// reviewHeader is what stands above the copy: what was redacted and left out,
// and the save under way.
func (m *Model) reviewHeader(width int) []string {
	v := m.open
	e := v.export
	room := max(1, width-2)
	line := func(style lipgloss.Style, text string) string {
		return " " + style.Render(ansi.Truncate(text, room, "…"))
	}
	summary := widgets.Counted(int(e.Findings), "redaction")
	if kinds := found(e.Categories); kinds != "" {
		summary += " · " + kinds
	}
	rows := []string{line(chrome.DefaultStyles.Bold, summary)}
	if left := leftOut(e); left != "" {
		rows = append(rows, line(chrome.DefaultStyles.Faint, "left out: "+left))
	}
	switch {
	case v.transfer != nil:
		rows = append(rows, " "+bar(v.transfer.done.Load(), v.transfer.total.Load(), min(20, width/4))+
			line(chrome.DefaultStyles.Busy, ansi.Truncate("saving to "+chrome.HomePath(v.target), max(1, room-24), "…")))
	case v.path != nil:
		rows = append(rows, " "+chrome.DefaultStyles.Muted.Render("save to ")+chrome.PromptLead()+v.path.View())
	case v.saved != nil:
		rows = append(rows, line(chrome.DefaultStyles.Success, "saved to "+chrome.HomePath(v.saved.Path)))
	default:
		rows = append(rows, line(chrome.DefaultStyles.Faint, "This is exactly what the file will hold."))
	}
	return append(rows, " "+chrome.DefaultStyles.Decor.Render(strings.Repeat("─", room)))
}

// phase is what a running export is doing.
func phase(e daemon.TraceExport) string {
	switch e.Phase {
	case "downloading":
		return "downloading the model"
	case "collecting":
		return "reading the session"
	case "scanning":
		return "finding secrets"
	case "packaging":
		return "putting the copy together"
	}
	return "checking the model"
}

// progress is how far the phase is, when it can tell.
func progress(e daemon.TraceExport) string {
	switch {
	case e.Total <= 0:
		return ""
	case e.Phase == "downloading":
		return size(e.Done) + " of " + size(e.Total)
	case e.Phase == "scanning":
		return percent(e.Done, e.Total) + " of the text"
	}
	return ""
}

func percent(done, total int64) string {
	if total <= 0 {
		return ""
	}
	return fmt.Sprintf("%d%%", min(100, done*100/total))
}

func bar(done, total int64, width int) string {
	width = max(4, width)
	filled := 0
	if total > 0 {
		filled = int(min(int64(width), done*int64(width)/total))
	}
	return chrome.DefaultStyles.Agent.Render(strings.Repeat("━", filled)) + chrome.DefaultStyles.Decor.Render(strings.Repeat("━", width-filled))
}

// size is a byte count in the units model downloads are advertised in.
func size(n int64) string {
	switch {
	case n < 1000:
		return fmt.Sprintf("%d B", n)
	case n < 1_000_000:
		return fmt.Sprintf("%d KB", (n+500)/1000)
	default:
		return fmt.Sprintf("%d MB", (n+500_000)/1_000_000)
	}
}

// problem is why an export stopped, and what to do about it.
func problem(e daemon.TraceExport) string {
	switch e.ErrorCode {
	case "download_stopped":
		return "Hugging Face stopped answering. What has arrived is kept, and the download goes on from there."
	case "disk_full":
		if e.BytesNeeded > 0 {
			return fmt.Sprintf("The export needs %s and the disk has %s free. Free up some space, then try again.", size(e.BytesNeeded), size(e.BytesFree))
		}
		return "The disk has too little free space. Free some up, then try again."
	case "too_large", "trace_too_large":
		if e.Scope == "session" {
			return "This session is too large to export. Try its latest turn."
		}
		return "This turn is too large to export."
	case "interrupted":
		return "albedo restarted during the export. Try again to start over."
	case "known_secret_survived":
		return "One of albedo's own credentials was still in the copy, so nothing was kept."
	}
	return sentence(cmp.Or(e.Error, "the export failed"))
}

func sentence(text string) string {
	first, rest := text[:1], text[1:]
	return strings.ToUpper(first) + strings.TrimSuffix(rest, ".") + "."
}

// failure phrases a refused or failed request for the footer.
func failure(err error) string {
	if api, ok := errors.AsType[*daemon.APIError](err); ok {
		if text, known := refusals[api.Code]; known {
			return text
		}
		if api.StatusCode == http.StatusNotFound {
			return "Exports are off, or this albedo has none. Look for export in /extensions."
		}
	}
	return screenstate.ReadFailure(err)
}

var refusals = map[string]string{
	"export_busy":           "Another export is running. Wait for it, or cancel it first.",
	"export_not_ready":      "Approve the copy before saving it.",
	"export_not_reviewable": "This export has no copy to check.",
	"model_in_use":          "An export is using the model. Wait for it, or cancel it first.",
	"precondition_failed":   "The copy changed since you opened it. Check it once more.",
	"session_not_found":     "This session no longer exists.",
}

//nolint:gosec // G101: names of kinds of secret, not secrets
var categories = map[string]string{
	"person":             "name",
	"address":            "address",
	"gov_id":             "government ID",
	"email":              "email",
	"financial":          "financial detail",
	"phone":              "phone number",
	"sensitive":          "sensitive detail",
	"date_of_birth":      "date of birth",
	"ip_address":         "IP address",
	"secret_token":       "token",
	"secret_password":    "password",
	"secret_connection":  "connection string",
	"secret_private_key": "private key",
	"opaque_blob":        "unreadable blob",
	"known_secret":       "albedo credential",
}

var omissions = map[string]string{
	"encrypted_reasoning":   "encrypted thought",
	"provider_opaque":       "provider item",
	"image":                 "image",
	"attachment":            "attached file",
	"tool_output_truncated": "shortened tool output",
	"oversized_text":        "very long text",
	"undecodable_row":       "unreadable row",
}

// wrapRows are rows of the copy wrapped to width, with the row's number in a
// gutter on its first line and ↳ on the later pieces of a long one.
func wrapRows(rows []daemon.ExportPreviewLine, width int) []previewLine {
	const gutter = 7
	room := max(1, width-gutter-1)
	var lines []previewLine
	for _, row := range rows {
		mark := fmt.Sprintf("%5d  ", row.Line)
		if row.Offset > 0 {
			mark = "    ↳  "
		}
		for part := range strings.SplitSeq(ansi.Hardwrap(styleMarkers(printable(row.Text)), room, true), "\n") {
			lines = append(lines, previewLine{
				text: chrome.DefaultStyles.Faint.Render(mark) + part, row: row.Line,
				marked: strings.Contains(part, "[REDACTED:"),
			})
			mark = strings.Repeat(" ", gutter)
		}
	}
	return lines
}

// marker is the daemon's redaction marker. It is only styled: a session's own
// text may hold the same string, so it never counts redactions.
var marker = regexp.MustCompile(`\[REDACTED:[a-z_]+#[0-9]+\]`)

func styleMarkers(text string) string {
	return marker.ReplaceAllStringFunc(text, func(text string) string { return chrome.DefaultStyles.Warning.Render(text) })
}

// printable keeps a row's text from moving the terminal: control characters
// become �.
func printable(text string) string {
	return strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) {
			return '�'
		}
		return r
	}, text)
}
