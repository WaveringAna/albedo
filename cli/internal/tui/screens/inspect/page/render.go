package page

import (
	"cmp"
	"slices"
	"strings"

	"albedo/cli/internal/tui/chat/transcript"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// setDoc takes a document and its rows, keeping the cursor on the row it was on.
func (m *Model) setDoc(doc *PageDocument) {
	m.Doc = doc
	var rows []widgets.ListRow
	if doc != nil {
		rows = make([]widgets.ListRow, len(doc.Rows))
		for i, row := range doc.Rows {
			rows[i] = pageEntry(row)
		}
	}
	m.SetRows(rows)
}

// focusRow moves the cursor to row id when the list shows it.
func (m *Model) focusRow(id string) {
	m.FocusKey(id)
}

// pageEntry is how a row reads in the list: its tone dot in front, its text,
// its quiet #id at the edge, grouped under its badge.
func pageEntry(row PageRow) widgets.ListRow {
	tag := ""
	if id := rowID(row); id != "" {
		tag = chrome.DefaultStyles.Faint.Render(id)
	}
	return widgets.ListRow{
		Key:     row.ID,
		Section: chrome.Text(row.Badge),
		Lead:    toneGlyph(row.Tone),
		Name:    row.Text,
		Tag:     tag,
		Faint:   row.Tone == ToneMuted,
		Search:  []string{row.ID, chrome.Text(row.Badge)},
		Detail:  func(width int) []string { return pageDetail(row, width) },
	}
}

// toneGlyph is the dot a row wears for its tone; plain rows get a quiet one.
func toneGlyph(tone string) string {
	switch tone {
	case ToneWarning, ToneActive:
		return toneStyle(tone).Render("●")
	case TonePlain, ToneMuted:
		return chrome.DefaultStyles.Faint.Render("·")
	}
	return chrome.DefaultStyles.Faint.Render("·")
}

// pageDetail is a row's pane: its text over its badge and id, then its
// detail paragraphs (and any fenced code blocks, faint and indented) wrapped to
// the pane.
func pageDetail(row PageRow, width int) []string {
	var metaParts []string
	if badge := chrome.Text(row.Badge); badge != "" {
		metaParts = append(metaParts, chrome.SingleLine(badge))
	}
	if id := rowID(row); id != "" {
		metaParts = append(metaParts, chrome.SingleLine(id))
	}
	lines := widgets.PaneTitle(chrome.SingleLine(row.Text), strings.Join(metaParts, " · "), width)
	return append(lines, pageDetailBody(chrome.Text(row.Detail), width)...)
}

func pageDetailBody(detail string, width int) []string {
	var lines []string
	inFence := false
	needGap := false
	for _, line := range transcript.PlainLines(detail) {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "```") {
			inFence = !inFence
			needGap = len(lines) > 0
			continue
		}
		if !inFence && trimmed == "" {
			needGap = len(lines) > 0
			continue
		}
		if needGap || len(lines) == 0 {
			lines = append(lines, "")
			needGap = false
		}
		if inFence && trimmed == "" {
			lines = append(lines, "")
			continue
		}
		for part := range strings.SplitSeq(ansi.Wrap(line, max(1, width), ""), "\n") {
			if inFence {
				part = chrome.DefaultStyles.Faint.Render(part)
			}
			lines = append(lines, part)
		}
	}
	return lines
}

// hasDetail reports whether any row has a detail, the only case the pane shows.
func (m *Model) hasDetail() bool {
	return m.Doc != nil && slices.ContainsFunc(m.Doc.Rows, func(r PageRow) bool { return chrome.Text(r.Detail) != "" })
}

// emptyText is what the list says when it has no rows.
func (m *Model) emptyText() string {
	switch {
	case m.Doc != nil:
		return m.Doc.Empty
	case m.Error != "":
		return strings.TrimPrefix(m.Command, "/") + " did not load"
	}
	return "loading " + strings.TrimPrefix(m.Command, "/") + "…"
}

// toneStyle is the color a badge wears for its tone.
func toneStyle(tone string) lipgloss.Style {
	switch tone {
	case ToneActive:
		return chrome.DefaultStyles.Success
	case ToneWarning:
		return chrome.DefaultStyles.Warning
	case ToneMuted:
		return chrome.DefaultStyles.Faint
	case TonePlain:
		return chrome.DefaultStyles.Muted
	}
	return chrome.DefaultStyles.Muted
}

// rowID is the quiet #id a row shows, unless its id is its text.
func rowID(row PageRow) string {
	if row.ID != row.Text {
		return "#" + row.ID
	}
	return ""
}

// pageNotice picks the wording for a finished action: the daemon's message
// when it sent one, else the action's label.
func pageNotice(msg pageActionExecutedMsg) string {
	notice := msg.Action.Label + " completed"
	if msg.Message != "" {
		return msg.Message
	}
	return notice
}

// Page draws the rows beside the highlighted row's detail; a prompt or a
// question takes the footer, and the filter rests while one is open.
func (m *Model) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	width := cmp.Or(m.Width, 80)
	lv := m.ListView
	if m.Mode != modeBrowse {
		lv = lv.Resting()
	}
	right := ""
	if m.Doc != nil {
		right = chrome.DefaultStyles.Faint.Render(m.Doc.Summary)
	}
	f := lv.ListFrame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render(m.Command), right, m.footer(render, width), m.emptyText())
	if m.Doc != nil && len(m.Doc.Rows) > 0 && !m.hasDetail() {
		f.Detail = nil
	}
	return f
}

// prompt is the line above the keys where an action asks for what it needs,
// blank while browsing or asking a question.
func (m *Model) prompt() string {
	if m.Mode == modeActions {
		labels := make([]string, len(m.Doc.Actions))
		for i, action := range m.Doc.Actions {
			labels[i] = action.Label
			if i == m.ActionIndex {
				labels[i] = "[" + action.Label + "]"
			}
		}
		return " Actions: " + strings.Join(labels, " · ")
	}
	if m.CurrentAction == nil {
		return ""
	}
	switch m.Mode {
	case modeChoice:
		var options []string
		for i, opt := range m.fieldChoices() {
			label := " " + opt + " "
			if i == m.ChoiceIndex {
				label = chrome.SelectedLine(label, 0)
			}
			options = append(options, label)
		}
		return " " + chrome.DefaultStyles.Prompt.Render(m.actionTitle()) + " " + chrome.PromptLead() + strings.Join(options, "")
	case modeText:
		return m.textLead() + m.TextInput.View()
	case modeBrowse, modeConfirm, modeActions:
		return ""
	}
	return ""
}

// actionTitle is the open action's label and the #id of the row it acts on.
func (m *Model) actionTitle() string {
	act := m.CurrentAction
	if row := m.currentRow(); act.Row && row != nil {
		if id := rowID(*row); id != "" {
			return act.Label + " " + id
		}
	}
	return act.Label
}

// textLead is what a text prompt says before its field.
func (m *Model) textLead() string {
	if m.CurrentAction == nil {
		return ""
	}
	field := cmp.Or(m.currentField().Label, m.CurrentAction.Label)
	return " " + chrome.DefaultStyles.Prompt.Render(m.actionTitle()+" · "+field) + " " + chrome.PromptLead()
}

// footer is the prompt or question above the keys and one status: a failure,
// a notice, or work in flight.
func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	if m.Mode == modeConfirm {
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	status, urgent := m.status()
	line := render(width, m.hints(), status, urgent)
	if prompt := m.prompt(); prompt != "" {
		return prompt + "\n" + line
	}
	return line
}

// status is the footer's state beside the keys; an urgent one takes a row of
// its own when the keys do not leave room for it.
func (m *Model) status() (string, bool) {
	switch {
	case m.Error != "":
		return chrome.DefaultStyles.Error.Render(m.Error), true
	case m.Busy:
		return chrome.DefaultStyles.Busy.Render("working…"), true
	case m.Notice != "":
		return chrome.DefaultStyles.Success.Render(m.Notice), true
	}
	return "", false
}

// hints is the keys for the mode the page is in, most important first.
func (m *Model) hints() []chrome.Hint {
	switch {
	case m.Busy:
		return []chrome.Hint{{Key: "esc", Does: "back"}}
	case m.Doc == nil:
		return []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "esc", Does: "back"}}
	case m.Mode == modeText:
		return []chrome.Hint{{Key: "enter", Does: "save"}, {Key: "esc", Does: "cancel"}}
	case m.Mode == modeChoice:
		return []chrome.Hint{{Key: chrome.HorizontalKeys, Does: "choose"}, {Key: "enter", Does: "apply"}, {Key: "esc", Does: "cancel"}}
	case m.Mode == modeActions:
		return []chrome.Hint{{Key: chrome.VerticalKeys, Does: "action"}, {Key: "enter", Does: "choose"}, {Key: "esc", Does: "cancel"}}
	}
	return m.browseHints()
}

// browseHints lists the first two of the row's chords, the menu that lists
// them all, the rest of the chords, then refresh, and esc last.
func (m *Model) browseHints() []chrome.Hint {
	var hints, chords []chrome.Hint
	if m.HasMultipleRows() {
		hints = append(hints, chrome.Hint{Key: chrome.VerticalKeys, Does: "select"})
	}
	for _, act := range m.Doc.Actions {
		if key := chrome.Text(act.KeyboardHint); key != "" && (!act.Row || m.currentRow() != nil) {
			chords = append(chords, chrome.Hint{Key: key, Does: act.Label})
		}
	}
	first := min(2, len(chords))
	hints = append(hints, chords[:first]...)
	if len(m.Doc.Actions) > 0 {
		hints = append(hints, chrome.Hint{Key: "ctrl+a", Does: "actions"})
	}
	hints = append(hints, chords[first:]...)
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, chrome.Hint{Key: "esc", Does: "back"})
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
