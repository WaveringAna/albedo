package computers

import (
	"fmt"
	"slices"
	"time"

	"albedo/cli/internal/attach"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/screens/settings/forms"
)

func (m *Model) Page() terminalui.Page { return m.PageWithFooter(chrome.FooterLine) }

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	self := ""
	if m.found != nil && m.found.Self != nil {
		self = chrome.DefaultStyles.Faint.Render("this computer is " + chrome.SingleLine(m.found.Self.Name))
	}
	frame := m.ListFrame(chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render("/settings › computers"), self, m.footer(render, max(1, m.Width)), "")
	var body func(width int) []string
	switch {
	case m.showing:
		body = m.ticketRows
	case m.form != nil:
		body = m.formRows
	case m.found == nil:
		body = m.guide
	default:
		return frame
	}
	frame.Filter, frame.Detail = "", nil
	frame.List = func(width, _ int) []string { return body(width) }
	return frame
}

func (m *Model) guide(width int) []string {
	text := "computers did not load · ctrl+r retries"
	switch {
	case m.elsewhere:
		text = "Open Albedo on that computer to add or remove its computers."
	case m.Loading:
		text = "loading your computers…"
	}
	return widgets.GuideText(width, chrome.DefaultStyles.Faint, text)
}

// rows are the two ways to link, the computer asking to join, and the linked
// ones.
func (m *Model) rows() []widgets.ListRow {
	action := func(key, name, desc string, detail ...string) widgets.ListRow {
		return widgets.ListRow{
			Key: key, Name: name, Desc: desc, Lead: chrome.DefaultStyles.You.Render("✦"),
			Detail: func(width int) []string {
				lines := widgets.PaneTitle(name, "", width)
				for _, text := range detail {
					for _, line := range widgets.WrapText(text, width, 4) {
						lines = append(lines, chrome.DefaultStyles.Muted.Render(line))
					}
				}
				return lines
			},
		}
	}
	add := action(addRow, "add a computer", "make a ticket for it", "The ticket works once, for five minutes. Paste it on the other computer.")
	if m.ticket != nil {
		add.Desc = "ticket ready"
	}
	join := action(joinRow, "join a computer", "with its ticket", "Make the ticket on the other computer, in /settings › computers or with albedo invite.")
	if m.joining != nil {
		join = action(joinRow, "waiting for "+chrome.SingleLine(m.joining.Name), m.joining.Code)
		join.Detail = func(width int) []string { return m.joiningRows(width) }
	}
	rows := []widgets.ListRow{add, join}
	for _, asking := range m.found.Pending {
		rows = append(rows, askingRow(asking))
	}
	for _, peer := range m.found.Peers {
		rows = append(rows, peerRow(peer))
	}
	return rows
}

func askingRow(asking protocol.MeshJoin) widgets.ListRow {
	name := chrome.SingleLine(asking.Name)
	return widgets.ListRow{
		Key: asking.ID, Section: "asking to join", Name: name, Desc: asking.Code,
		Lead: chrome.DefaultStyles.Warning.Render("?"), LeadAction: chrome.Hint{Key: "enter", Does: "link"},
		Detail: func(width int) []string {
			lines := append(widgets.PaneTitle(name+" wants to join", "", width), "", codeLine(asking.Code), "")
			return append(lines, faintText("enter links it, if "+name+" shows the same code", width)...)
		},
	}
}

func peerRow(peer protocol.MeshPeer) widgets.ListRow {
	name, state := chrome.SingleLine(peer.Name), "offline"
	lead := chrome.DefaultStyles.Faint.Render("·")
	if peer.Online {
		state, lead = "online", chrome.DefaultStyles.Success.Render("●")
	}
	return widgets.ListRow{
		Key: peer.ID, Section: "linked", Name: name, Desc: state, Lead: lead,
		Detail: func(width int) []string {
			return append(widgets.PaneTitle(name, state, width), widgets.FactRows("id", attach.ShortID(peer.ID), width)...)
		},
	}
}

func codeLine(code string) string { return "  " + chrome.DefaultStyles.Prompt.Bold(true).Render(code) }

func faintText(text string, width int) []string {
	lines := widgets.WrapText(text, width, 4)
	for i, line := range lines {
		lines[i] = chrome.DefaultStyles.Faint.Render(line)
	}
	return lines
}

func (m *Model) joiningRows(width int) []string {
	name := chrome.SingleLine(m.joining.Name)
	lines := append(widgets.PaneTitle("waiting for "+name, "", width), "", codeLine(m.joining.Code), "")
	return append(lines, faintText("link this computer on "+name+", in /settings › computers or with albedo accept "+m.joining.Code+", if it shows the same code", width)...)
}

// ticketRows is the open ticket on the whole screen, unbroken by styling so a
// terminal selection copies it.
func (m *Model) ticketRows(width int) []string {
	left := time.Unix(m.ticket.ExpiresAt, 0).Sub(m.now()).Round(time.Second)
	left = max(0, left)
	rows := []string{
		chrome.DefaultStyles.Bold.Render("ticket ready") + chrome.DefaultStyles.Faint.Render(fmt.Sprintf(" · %d:%02d left", int(left.Minutes()), int(left.Seconds())%60)),
		"",
	}
	room := max(1, width-4)
	for part := range slices.Chunk([]rune(m.ticket.Ticket), room) {
		rows = append(rows, chrome.DefaultStyles.Prompt.Render(string(part)))
	}
	rows = append(rows, "")
	rows = append(rows, faintText("Paste it on the other computer in /settings › computers, or run albedo join there. It then shows up here to link.", room)...)
	return widgets.Inset(rows)
}

func (m *Model) formRows(width int) []string {
	title := "name this computer"
	if m.form.joins {
		title = "join a computer"
	}
	rows := []string{chrome.DefaultStyles.Bold.Render(title), ""}
	const pad = 9
	m.form.Fit(width - pad - 6)
	for i, field := range m.form.fields {
		rows = append(rows, forms.Row(i == m.form.Focus, field, pad, m.form.Inputs[field].View(), width-1))
	}
	return widgets.Inset(rows)
}

func (m *Model) status() (string, bool) {
	switch {
	case m.Error != "":
		return chrome.DefaultStyles.Error.Render(m.Error), true
	case m.Saving:
		return chrome.DefaultStyles.Busy.Render("asking…"), true
	case m.Notice != "":
		return chrome.DefaultStyles.Success.Render(m.Notice), true
	}
	return "", false
}

func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	if m.confirm.Asking() {
		return m.confirm.RenderFooter(render, width, m.Error)
	}
	status, urgent := m.status()
	return render(width, m.hints(), status, urgent)
}

func (m *Model) hints() []chrome.Hint {
	back := chrome.Hint{Key: "esc", Does: "back"}
	switch {
	case m.showing:
		return []chrome.Hint{{Key: "ctrl+l", Does: "copy"}, back}
	case m.form != nil:
		does := "create ticket"
		if m.form.joins {
			does = "join"
		}
		hints := []chrome.Hint{{Key: "ctrl+s", Does: does}}
		if len(m.form.fields) > 1 {
			hints = append(hints, chrome.Hint{Key: chrome.TabArrowKeys, Does: "move"})
		} else {
			hints[0].Key = "enter"
		}
		return append(hints, chrome.Hint{Key: "esc", Does: "cancel"})
	case m.elsewhere:
		return []chrome.Hint{back}
	case m.found == nil:
		return []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, back}
	}
	var hints []chrome.Hint
	row, _ := m.HighlightedListRow()
	switch {
	case row.Key == addRow || row.Key == joinRow:
		hints = append(hints, chrome.Hint{Key: "enter", Does: "open"})
	case row.LeadAction.Does != "":
		hints = append(hints, row.LeadAction)
	}
	hints = append(hints, chrome.Hint{Key: chrome.VerticalKeys, Does: "select"}, chrome.Hint{Key: "ctrl+o", Does: "add"})
	if row.Section == "linked" {
		hints = append(hints, chrome.Hint{Key: "ctrl+d", Does: "remove"})
	}
	return append(hints, chrome.Hint{Key: "ctrl+r", Does: "refresh"}, back)
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
