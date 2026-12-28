package agents

import (
	"fmt"
	"maps"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/chat/started"

	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

func nodeState(n *agentNode) string {
	switch {
	case n.id == agentsYou:
		return "that's you"
	case n.closed:
		return "closed"
	case n.blocked != "":
		return "blocked"
	case n.closedOut():
		return "archived"
	case n.session.Status.Phase != nil:
		switch *n.session.Status.Phase {
		case daemon.PhasePreparing:
			return "preparing"
		case daemon.PhaseInterrupted:
			return "interrupting"
		case daemon.PhaseIdle, daemon.PhaseResting:
			return "idle"
		case daemon.PhaseReasoning, daemon.PhaseTool, daemon.PhaseModel, daemon.PhaseCompacting:
			return "running"
		default:
			return "running"
		}
	case n.running:
		return "running"
	case n.peer:
		return "outside this tree"
	default:
		return "idle"
	}
}

func styledHue(hue chrome.RGB, text string) string {
	return chrome.Sgr(hue.Hex(), "") + text + chrome.AnsiReset
}

func (m *Model) nodeMeta(node *agentNode) string {
	var meta []string
	if node.model != "" {
		meta = append(meta, chrome.SingleLine(node.model))
	}
	if node.id != agentsYou {
		meta = append(meta, fmt.Sprintf("depth %d", node.depth))
	}
	if parent := m.nodes[node.parent]; parent != nil {
		meta = append(meta, "parent "+chrome.SingleLine(parent.name))
	}
	return strings.Join(meta, " · ")
}

func appendWrappedField(rows []string, label, text string, width int) []string {
	if text == "" {
		return rows
	}
	rows = append(rows, chrome.DefaultStyles.Muted.Render(label))
	wrapped := strings.Split(ansi.Wrap(chrome.PlainText(text), max(1, width), " "), "\n")
	if len(wrapped) > 3 {
		wrapped = wrapped[:3]
		wrapped[2] = ansi.Truncate(wrapped[2], max(1, width-1), "") + "…"
	}
	return append(rows, wrapped...)
}

func appendNodeMail(rows []string, mail []agentMail, width int, mailHue chrome.RGB) []string {
	if len(mail) == 0 {
		return rows
	}
	rows = append(rows, chrome.DefaultStyles.Muted.Render("mail"))
	for _, item := range mail[max(0, len(mail)-5):] {
		arrow := chrome.DefaultStyles.Faint.Render("→ ")
		if item.incoming {
			arrow = styledHue(mailHue, "← ")
		}
		rows = append(rows, ansi.Truncate(arrow+chrome.SingleLine(item.who)+" "+chrome.DefaultStyles.Faint.Render(chrome.SingleLine(item.kind)), width, "…"))
	}
	return append(rows, "")
}

func (m *Model) paneHeader() []string {
	// One column goes to the space after the divider.
	width := m.paneWidth() - 1
	if width <= 0 {
		width = max(1, m.Width-2)
	}
	rows := make([]string, 0, 12)
	if fold := m.folds[m.selected]; fold != nil {
		return m.foldPane(fold, width)
	}
	node := m.nodes[m.selected]
	if node == nil || width <= 0 {
		return rows
	}
	colors := chrome.AgentColors()
	rows = append(rows, styledHue(node.hue, "● ")+chrome.DefaultStyles.Bold.Render(chrome.SingleLine(node.name))+"  "+chrome.DefaultStyles.Faint.Render(nodeState(node)))
	rows = append(rows, chrome.DefaultStyles.Faint.Render(ansi.Truncate(m.nodeMeta(node), width, "…")))
	if usage := providerCall(node.usage); usage != "" {
		rows = append(rows, chrome.DefaultStyles.Faint.Render(ansi.Truncate(usage, width, "…")))
	}
	rows = append(rows, "")
	rows = appendWrappedField(rows, "request", node.currentRequest, width)
	rows = appendWrappedField(rows, "latest", node.latestProgress, width)
	rows = appendNodeMail(rows, node.mail, width, colors.Mail)
	live := chrome.DefaultStyles.Muted.Render("tail")
	if node.running {
		live += " " + styledHue(node.hue, "●") + chrome.DefaultStyles.Faint.Render(" live")
	}
	if node.tail.omitted || node.preview.omitted {
		live += chrome.DefaultStyles.Faint.Render(" · earlier output omitted")
	}
	return append(rows, live)
}

func plural(n int, what string) string {
	if n != 1 {
		what += "s"
	}
	return fmt.Sprintf("%d %s", n, what)
}

// providerCall words what the provider reported for an agent's latest call, or
// is empty when no call was reported.
func providerCall(usage *daemon.Usage) string {
	if usage == nil {
		return ""
	}
	var parts []string
	if usage.PromptTokens != nil {
		parts = append(parts, compactCount(int(*usage.PromptTokens))+" in")
	}
	if usage.CompletionTokens != nil {
		parts = append(parts, compactCount(int(*usage.CompletionTokens))+" out")
	}
	return "last call " + strings.Join(parts, " · ") + " tok"
}

// foldPane lists a fold's closed agents, newest turn first, ending in a
// blank row where an agent's pane has its tail heading.
func (m *Model) foldPane(f *agentFold, width int) []string {
	glyph, verb := "▸ ", "enter or → shows them"
	if f.open {
		glyph, verb = "▾ ", "enter or ← folds them"
	}
	rows := []string{
		chrome.DefaultStyles.Faint.Render(glyph) + chrome.DefaultStyles.Bold.Render(plural(len(f.members), "closed agent")),
		chrome.DefaultStyles.Faint.Render(ansi.Truncate("under "+chrome.SingleLine(m.label(f.parent, ""))+" · "+verb, width, "…")),
		"",
	}
	for _, id := range f.members {
		n := m.nodes[id]
		rows = append(rows, ansi.Truncate(chrome.DefaultStyles.Faint.Render("✓ ")+chrome.SingleLine(n.name)+chrome.DefaultStyles.Faint.Render("  "+chrome.SingleLine(n.model)), width, "…"))
	}
	return append(rows, "")
}

func (m *Model) pane(height int) []string {
	rows := m.paneHeader()
	if m.folds[m.selected] != nil {
		return rows
	}
	room := max(0, height-len(rows))
	if room == 0 || len(rows) == 0 {
		return rows
	}
	wrapped := m.tailCache.rows
	if len(wrapped) == 0 {
		return append(rows, chrome.DefaultStyles.Faint.Render("nothing yet"))
	}
	end := len(wrapped) - min(m.tailOffset, max(0, len(wrapped)-room))
	return append(rows, wrapped[max(0, end-room):end]...)
}

// drawTail wraps one tail line to width and styles it by kind.
func drawTail(line tailLine, width, limit int) []string {
	gutter, inner := "", width
	format := func(s ...string) string { return strings.Join(s, "") }
	text := line.text
	switch line.kind {
	case tailText:
		text = started.Names(text)
	case tailThinking:
		format = func(s ...string) string { return chrome.DefaultStyles.Faint.Render(chrome.AnsiItalic + s[0]) }
	case tailCode:
		gutter, inner, format = chrome.DefaultStyles.Decor.Render("│ "), width-2, chrome.DefaultStyles.Muted.Render
	case tailOutput:
		gutter, inner, format = chrome.DefaultStyles.Decor.Render("⎿ "), width-2, chrome.DefaultStyles.Faint.Render
	case tailMeta:
		format = chrome.DefaultStyles.Faint.Render
	}
	wrapped := ansi.Hardwrap(text, max(8, inner), true)
	start := len(wrapped)
	for range limit {
		index := strings.LastIndexByte(wrapped[:start], '\n')
		if index < 0 {
			start = 0
			break
		}
		start = index
	}
	if start > 0 {
		start++
	}
	var out []string
	for part := range strings.SplitSeq(wrapped[start:], "\n") {
		// A cached row must not retain the rest of a long wrapped line.
		out = append(out, gutter+format(strings.Clone(part)))
	}
	return out
}

// graphOffset scrolls a tall swarm so the selected dot and its children's
// dots stay in view, the selected one first when both do not fit.
func (m *Model) graphOffset(height int) int {
	_, y, ok := m.at(m.selected)
	if !ok {
		return 0
	}
	bottom := y + 3
	for _, child := range m.nodes {
		if child.parent == m.selected {
			bottom = max(bottom, child.y+2)
		}
	}
	return max(0, min(bottom-height, y-1))
}

func (m *Model) headerStats() string {
	live, written := 0, 0
	for id, node := range m.nodes {
		if id == agentsYou {
			continue
		}
		if node.running {
			live++
		}
		written += node.outputBytes
	}
	return chrome.DefaultStyles.Faint.Render(fmt.Sprintf("%d agents · %d running · ▴%s out", len(m.nodes)-1, live, compactBytes(written)))
}

func (m *Model) renderCanvas(width, height int) []string {
	m.graphHeight = height
	if height == 0 {
		return nil
	}
	if !m.graph {
		return m.renderList(width, height)
	}
	canvas := newCanvas(width, height, m.graphOffset(height))
	m.drawEdges(canvas)
	m.drawNodes(canvas)
	lines := make([]string, height)
	for i := range lines {
		lines[i] = canvas.line(i)
	}
	return lines
}

func (m *Model) stackedSummary() []string {
	// The stacked detail has no live tail. Omit its tail heading.
	header := m.paneHeader()
	header = header[:max(0, len(header)-1)]
	for len(header) > 0 && header[len(header)-1] == "" {
		header = header[:len(header)-1]
	}
	return header
}

func (m *Model) statusLine() string {
	switch {
	case m.rename.Active():
		status := chrome.DefaultStyles.Muted.Render("rename ") + chrome.DefaultStyles.Bold.Render(m.label(m.rename.ID, ""))
		if node := m.nodes[m.rename.ID]; node != nil && node.address != "" {
			status += chrome.DefaultStyles.Faint.Render(" · its family can still mail it at ") + chrome.DefaultStyles.Muted.Render(node.address)
		}
		return status
	case m.err != nil:
		return chrome.DefaultStyles.Error.Render(m.err.Error() + " · ctrl+l retries")
	case len(m.pendingOperations) > 0:
		ids := slices.Sorted(maps.Keys(m.pendingOperations))
		return chrome.DefaultStyles.Error.Render("Unresolved request: " + strings.Join(ids, ", "))
	case m.noticeT > 0:
		return chrome.DefaultStyles.Muted.Render(m.notice)
	default:
		return ""
	}
}

func (m *Model) inputPlaceholderView() string {
	if m.input.Value() != "" {
		return m.input.View()
	}
	if m.folds[m.selected] != nil {
		return chrome.DefaultStyles.Faint.Render("closed agents, folded · pick one to message it")
	}
	target := m.label(m.selected, "agent")
	return chrome.DefaultStyles.Faint.Render("message " + target + "…  or /spawn <name> <task>")
}

func (m *Model) footerActions(render chrome.FooterRenderer) []string {
	if m.confirm.Asking() {
		return strings.Split(m.confirm.RenderFooter(render, max(1, m.Width), ""), "\n")
	}
	actions := []string{" " + m.statusLine()}
	hints := m.hints()
	switch node := m.nodes[m.rename.ID]; {
	case m.find.active():
		return append(actions, " "+m.findLine(), render(m.Width, hints, "", false))
	case node != nil && m.rename.Active():
		draft := " " + chrome.DefaultStyles.Prompt.Render("✎ ") + m.rename.View(m.Width-chrome.PromptMarkWidth-1)
		keys := render(m.Width, chrome.RenameHints(), "", false)
		note := chrome.DefaultStyles.Faint.Render("empty restores " + renameBlank(node))
		return append(actions, draft, keys+chrome.DefaultStyles.Decor.Render(" · ")+note)
	default:
		return append(actions, " "+chrome.PromptLead()+m.inputPlaceholderView(), render(m.Width, hints, "", false))
	}
}

func (m *Model) View() string { return m.ViewWithFooter(chrome.FooterLine) }
func (m *Model) ViewWithFooter(render chrome.FooterRenderer) string {
	if m.Width <= 0 || m.Height <= 0 {
		return ""
	}
	page := terminalui.Graph{
		Header:  chrome.TitleRule(m.Width-1, chrome.Brand("albedo")+" "+chrome.DefaultStyles.Muted.Render("/agents"), m.headerStats()),
		Divider: chrome.DefaultStyles.Decor.Render("│"),
		Detail:  m.pane,
		Canvas:  m.renderCanvas,
	}
	if m.paneWidth() == 0 {
		page.Summary = m.stackedSummary()
		page.Rule = chrome.DefaultStyles.Decor.Render(strings.Repeat("─", max(0, m.Width-2)))
	}
	page.Actions = m.footerActions(render)
	return page.Render(m.Width, m.Height)
}

func (m *Model) hints() []chrome.Hint {
	if m.find.active() {
		return []chrome.Hint{{Key: chrome.VerticalKeys, Does: "next match"}, {Key: "enter", Does: "open"}, {Key: "esc", Does: "back"}}
	}
	verb, exit := "open", "back"
	if m.input.Value() != "" {
		verb, exit = "send", "clear draft"
	}
	hints := []chrome.Hint{{Key: "tab", Does: "next agent"}, {Key: "enter", Does: verb}, {Key: "ctrl+r", Does: "rename"}, {Key: "ctrl+x", Does: "delete"}, {Key: "ctrl+f", Does: "find"}, {Key: "ctrl+t", Does: m.otherView()}, {Key: "esc", Does: exit}}
	if f := m.folds[m.selected]; f != nil {
		hints = []chrome.Hint{{Key: "tab", Does: "next agent"}, {Key: "enter", Does: "show"}, {Key: "ctrl+f", Does: "find"}, {Key: "esc", Does: exit}}
		if f.open {
			hints[1].Does = "fold"
		}
	}
	return hints
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	if m.rename.Active() {
		return render(width, chrome.RenameHints(), "", false)
	}
	return render(width, m.hints(), "", false)
}

func (m *Model) nodeAt(x, y int) string {
	for _, target := range m.nodeTargets {
		if y == target.y && x >= target.x && x < target.end {
			return target.id
		}
	}
	return ""
}
