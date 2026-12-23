package modelpicker

import (
	"cmp"
	"fmt"
	"slices"
	"strconv"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/terminalui"

	"charm.land/bubbles/v2/textinput"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// modelColumns are the widths every listed row shares, so the effort ladders
// line up.
type modelColumns struct{ name, slots, label, tag int }

func (c modelColumns) cluster() int {
	switch {
	case c.slots == 0:
		return 0
	case c.label == 0:
		return c.slots + 4
	}
	return c.slots + 5 + c.label
}

func (r modelRow) displayName() string {
	if r.cyberAccess == "daybreak_blue" {
		return r.label + " · Daybreak Blue"
	}
	return r.label
}

func (m *Picker) layout(width int) modelColumns {
	var c modelColumns
	for _, r := range m.rows {
		if r.typed {
			continue
		}
		c.name = max(c.name, ansi.StringWidth(r.displayName()))
		c.slots = max(c.slots, len(effortSteps(r.model.Efforts)))
		for _, level := range m.effortLevelsFor(r) {
			c.label = max(c.label, ansi.StringWidth(m.names.effortChoiceLabel(level)))
		}
		c.tag = max(c.tag, ansi.StringWidth(m.tag(r)))
	}
	room := width - modelRowPrefix - 1
	if c.tag > 0 {
		room -= c.tag + 2
	}
	// Narrow rows shorten names first, then drop the label, then the ladder.
	longest := c.name
	over := func() bool { return c.name+min(c.cluster(), 1)*2+c.cluster() > room }
	fit := func() { c.name = min(longest, max(min(longest, 16), room-min(c.cluster(), 1)*2-c.cluster())) }
	if over() {
		fit()
	}
	if over() {
		c.label = 0
		fit()
	}
	if over() {
		c.slots = 0
	}
	c.name = max(1, min(c.name, room))
	return c
}

// tag names a listed row's standing: the session's model, or the model the
// profile opens new sessions with.
func (m *Picker) tag(r modelRow) string {
	switch {
	case r.typed:
		return ""
	case r.profile == m.profile && r.model.ID == m.model && r.cyberAccess == m.cyberAccess:
		return "current"
	case r.cyberAccess == "" && r.profile == m.startingProfile && r.model.ID == m.catalog(r.profile).settings.Model:
		return "default"
	}
	return ""
}

func (m *Picker) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Picker) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	width := cmp.Or(m.width, 80)
	pick := &terminalui.RowPick{}
	f := terminalui.Page{
		Pick:   pick,
		Title:  chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/model"),
		Meta:   m.selection(),
		Filter: chrome.PromptLead() + m.search.View(),
		List:   func(w, h int) []string { return m.list(w, h, pick) },
		Detail: m.details,
		Footer: m.footer(render, width),
	}
	if r, ok := m.highlighted(); ok {
		f.Summary = m.summary(r)
	}
	return f
}

// selection is the session's profile, model and effort for the title.
func (m *Picker) selection() string {
	label := m.names.ModelLabel(daemon.Model{ID: m.model})
	modelDefault := ""
	models := m.catalog(m.profile).models
	for _, model := range models {
		if model.ID == m.model {
			label = m.names.ModelLabelAmong(model, models)
			modelDefault = model.DefaultEffort
			break
		}
	}
	if m.cyberAccess == "daybreak_blue" {
		label += " · Daybreak Blue (current)"
	}
	model := chrome.DefaultStyles.Muted.Render(label)
	if m.effort != "" {
		profile := ""
		if effort := m.catalog(m.profile).settings.Effort; effort != nil {
			profile = *effort
		}
		model += chrome.DefaultStyles.Faint.Render(m.names.LevelJoin() + m.names.ReasoningValue(m.effort, modelDefault, profile))
	}
	selection := chrome.DefaultStyles.Faint.Render(m.profile) + chrome.DefaultStyles.Decor.Render(" · ") + model
	// Keep the current model visible when its display name and effective level
	// leave no room for the profile beside the screen title.
	available := max(0, cmp.Or(m.width, 80)-ansi.StringWidth(chrome.Brand("albedo")+" /model")-4)
	if ansi.StringWidth(selection) > available {
		return ansi.Truncate(model, available, "…")
	}
	return selection
}

type modelListLine struct {
	text string
	row  int
}

// list renders the rows grouped by profile at exactly width × height.
func (m *Picker) list(width, height int, pick *terminalui.RowPick) []string {
	cols := m.layout(width)
	// Rules and notes are drawn here; a model row only once it shows.
	all, selectedAt := m.buildListLines(width, height)
	return widgets.DrawWindow(len(all), func(i int) string {
		line := all[i]
		if line.row < 0 {
			return line.text
		}
		pick.Row(i-widgets.WindowStart(len(all), selectedAt, height), line.row, m.cursor)
		return m.row(m.rows[line.row], line.row == m.cursor, width, cols)
	}, selectedAt, width, height)
}

func (m *Picker) buildListLines(width, height int) ([]modelListLine, int) {
	var all []modelListLine
	selectedAt := -1
	appendNote := func(text string) { all = append(all, modelListLine{text: text, row: -1}) }
	appendSection := func(label string, count int) {
		if len(all) > 0 && height >= 10 {
			appendNote("")
		}
		appendNote(chrome.SectionRule(label, count, width))
	}
	appendRow := func(index int) {
		if index == m.cursor {
			selectedAt = len(all)
		}
		all = append(all, modelListLine{row: index})
	}

	i := 0
	for i < len(m.rows) && !m.rows[i].typed {
		start, profile := i, m.rows[i].profile
		i = modelProfileGroupEnd(m.rows, start, profile)
		appendSection(profile, i-start)
		for j := start; j < i; j++ {
			appendRow(j)
		}
		if note := m.profileListNote(profile); note != "" {
			appendNote(note)
		}
	}
	if i < len(m.rows) {
		appendSection("as typed", len(m.rows)-i)
		for ; i < len(m.rows); i++ {
			appendRow(i)
		}
	}
	if len(m.rows) == 0 {
		appendNote(chrome.DefaultStyles.Faint.Render("  no models match"))
	}
	return all, selectedAt
}

func modelProfileGroupEnd(rows []modelRow, start int, profile string) int {
	end := start
	for end < len(rows) && !rows[end].typed && rows[end].profile == profile {
		end++
	}
	return end
}

func (m *Picker) profileListNote(profile string) string {
	switch c := m.catalog(profile); {
	case c.loading:
		return chrome.DefaultStyles.Faint.Render("  listing models…")
	case c.failed:
		return chrome.DefaultStyles.Faint.Render("  Could not list models. Type a model ID to continue.")
	default:
		return ""
	}
}

func (m *Picker) row(r modelRow, selected bool, width int, cols modelColumns) string {
	bar, nameStyle := " ", lipgloss.NewStyle()
	if selected {
		bar, nameStyle = chrome.SelectBar(), chrome.DefaultStyles.Bold
	}
	line := bar + " "
	if r.typed {
		line += nameStyle.Render(ansi.Truncate(r.model.ID, max(1, width/2), "…")) + chrome.DefaultStyles.Faint.Render("  on "+r.profile)
	} else {
		line += widgets.MarkedCell(r.displayName(), r.hits, cols.name, nameStyle)
		if cols.cluster() > 0 {
			line += "  " + m.ladder(r, selected, cols)
		}
		if tag := m.tag(r); tag != "" {
			style := chrome.DefaultStyles.Faint
			if tag == "current" {
				style = chrome.DefaultStyles.Success
			}
			line += strings.Repeat(" ", max(2, width-ansi.StringWidth(line)-ansi.StringWidth(tag)-1)) + style.Render(tag)
		}
	}
	if selected {
		return chrome.SelectedLine(line, width)
	}
	return line
}

// ladder draws a row's effort as squares filling toward the highest level,
// with arrows on the selected row where there is a level to step to.
func (m *Picker) ladder(r modelRow, selected bool, cols modelColumns) string {
	levels := r.model.Efforts
	if len(levels) == 0 {
		return strings.Repeat(" ", cols.cluster())
	}
	effort := m.rowEffort(r)
	steps := effortSteps(levels)
	filled := slices.Index(steps, ReasoningEffort(effort, r.model.DefaultEffort, m.rowProfileEffort(r))) + 1
	var squares strings.Builder
	for i := range cols.slots {
		switch {
		case i >= len(steps):
			squares.WriteByte(' ')
		case i >= filled:
			squares.WriteString(chrome.DefaultStyles.Decor.Render("▱"))
		case selected:
			squares.WriteString(chrome.BrandInk(float64(i) / float64(max(1, len(steps)-1))).Render("▰"))
		default:
			squares.WriteString(chrome.DefaultStyles.Muted.Render("▰"))
		}
	}
	arrow := func(glyph string, open bool) string {
		if !selected {
			return " "
		}
		if open {
			return chrome.DefaultStyles.Muted.Render(glyph)
		}
		return chrome.DefaultStyles.Decor.Render(glyph)
	}
	choices := m.effortLevelsFor(r)
	primary := ReasoningEffort(effort, r.model.DefaultEffort, m.rowProfileEffort(r))
	if primary == "" {
		primary = "inherit"
	}
	at := slices.Index(choices, primary)
	out := arrow("‹", at > 0) + " " + squares.String() + " " + arrow("›", at < len(choices)-1)
	if cols.label > 0 {
		label := chrome.DefaultStyles.Faint
		if selected {
			label = lipgloss.NewStyle()
		}
		out += " " + label.Render(chrome.Cell(m.effortDescription(r), cols.label, false))
	}
	return out
}

// facts are what the catalog knows about a row's model, as label and value.
func (m *Picker) facts(r modelRow) [][2]string {
	var facts [][2]string
	if name := strings.TrimSpace(r.model.Label); name != "" && name != r.model.ID && m.names == NamesIDs {
		facts = append(facts, [2]string{"name", name})
	}
	if r.label != r.model.ID {
		facts = append(facts, [2]string{"model id", r.model.ID})
	}
	if r.model.Context > 0 {
		facts = append(facts, [2]string{"context", compactTokens(m.window(r)) + " tokens"})
	}
	if raisable(r.model) {
		state := chrome.DefaultStyles.Faint.Render("default") + chrome.DefaultStyles.Decor.Render(" · ") +
			chrome.DefaultStyles.Faint.Render("tab raises to "+compactTokens(r.model.MaxContext))
		if r.model.Raised {
			state = chrome.BrandInk(1).Bold(true).Render("raised") + chrome.DefaultStyles.Decor.Render(" · ") +
				chrome.DefaultStyles.Faint.Render("tab restores "+compactTokens(r.model.Context))
		}
		facts = append(facts, [2]string{"cap", state})
	}
	if m.compactable(r) {
		facts = append(facts, [2]string{"compact", m.compactFact(r)})
	}
	if r.model.Output > 0 {
		facts = append(facts, [2]string{"output", compactTokens(r.model.Output) + " tokens"})
	}
	if len(r.model.Input) > 0 {
		facts = append(facts, [2]string{"input", strings.Join(r.model.Input, ", ")})
	}
	return facts
}

// compactFact is where a row's model compacts: the window field while it is
// open, else the saved window.
func (m *Picker) compactFact(r modelRow) string {
	faint, dot := chrome.DefaultStyles.Faint, chrome.DefaultStyles.Decor.Render(" · ")
	switch {
	case m.editing:
		return m.edit.View()
	case r.model.CompactAt == 0 && r.model.Context == 0:
		return faint.Render("unset")
	case r.model.CompactAt == 0:
		return faint.Render("model window")
	}
	return "at " + compactTokens(r.model.CompactAt) + dot + faint.Render("all sessions")
}

// compactTokensOrEmpty seeds the window field: nothing for no window.
func compactTokensOrEmpty(n int) string {
	if n == 0 {
		return ""
	}
	if n%1000 == 0 {
		return fmt.Sprintf("%dk", n/1000)
	}
	return strconv.Itoa(n)
}

// newWindowField is the details pane's window input.
func newWindowField() textinput.Model {
	input := chrome.NewField()
	input.Prompt = ""
	input.Placeholder = "100k"
	input.SetWidth(10)
	st := input.Styles()
	st.Focused.Placeholder = chrome.DefaultStyles.Faint
	input.SetStyles(st)
	input.Focus()
	return input
}

// compactTokens writes a token count as 8k, 400k or 1.05m.
func compactTokens(n int) string {
	switch {
	case n >= 1_000_000:
		return strings.TrimSuffix(strings.TrimRight(fmt.Sprintf("%.2f", float64(n)/1e6), "0"), ".") + "m"
	case n >= 1000:
		return fmt.Sprintf("%dk", n/1000)
	}
	return strconv.Itoa(n)
}

// summary is the highlighted row's facts on one line, for narrow screens.
func (m *Picker) summary(r modelRow) string {
	if m.editing {
		return "compact  " + m.edit.View()
	}
	if r.typed {
		return chrome.DefaultStyles.Faint.Render("sent to " + r.profile + " as typed")
	}
	var parts []string
	if r.model.Context > 0 {
		parts = append(parts, compactTokens(m.window(r))+" context")
	}
	if raisable(r.model) && r.model.Raised {
		parts = append(parts, "cap raised")
	}
	if r.model.CompactAt > 0 {
		parts = append(parts, "compacts at "+compactTokens(r.model.CompactAt))
	}
	if r.model.Output > 0 {
		parts = append(parts, compactTokens(r.model.Output)+" output")
	}
	if len(r.model.Input) > 0 {
		parts = append(parts, strings.Join(r.model.Input, ", "))
	}
	if effort := m.rowEffort(r); effort != "" {
		parts = append(parts, m.effortDescription(r))
	}
	return chrome.DefaultStyles.Faint.Render(strings.Join(parts, " · "))
}

// details renders the highlighted row's pane at exactly width × height.
func (m *Picker) details(width, height int) []string {
	inner := max(1, width-2)
	r, ok := m.highlighted()
	if !ok {
		return widgets.PaneBox([]string{"", chrome.DefaultStyles.Muted.Render("nothing matches"), chrome.DefaultStyles.Faint.Render("Type a model ID to use it as entered")}, inner, width, height)
	}
	lines := m.detailHeaderLines(r, inner)
	if r.typed {
		lines = appendModelDetailNote(lines, r.profile+" does not list this id; it is sent as typed, with your reasoning choice.", inner)
	} else {
		lines = m.appendListedModelDetails(lines, r, inner)
	}
	lines = append(lines, "")
	lines = appendModelDetailNote(lines, "Enter switches this session, and new sessions start here too. Ctrl+S also saves the reasoning on this profile.", inner)
	return widgets.PaneBox(lines, inner, width, height)
}

func (m *Picker) detailHeaderLines(r modelRow, inner int) []string {
	var lines []string
	for _, line := range widgets.WrapText(r.displayName(), inner, 2) {
		lines = append(lines, chrome.DefaultStyles.Bold.Render(line))
	}
	meta := []string{chrome.DefaultStyles.Muted.Render(r.profile)}
	if protocol := m.catalog(r.profile).settings.Protocol; protocol != "" {
		meta = append(meta, chrome.DefaultStyles.Faint.Render(protocol))
	}
	if tag := m.tag(r); tag != "" {
		style := chrome.DefaultStyles.Faint
		if tag == "current" {
			style = chrome.DefaultStyles.Success
		}
		meta = append(meta, style.Render(tag))
	}
	return append(lines, strings.Join(meta, chrome.DefaultStyles.Decor.Render(" · ")), chrome.DefaultStyles.Decor.Render(strings.Repeat("─", inner)))
}

func (m *Picker) appendListedModelDetails(lines []string, r modelRow, inner int) []string {
	if r.model.CyberStatus == "unknown" {
		lines = appendModelDetailNote(lines, "Daybreak Blue could not be verified. "+r.model.CyberDetail, inner)
	}
	facts := append(m.reasoningFacts(r), m.facts(r)...)
	for _, fact := range facts {
		lines = append(lines, widgets.FactRows(fact[0], fact[1], inner)...)
	}
	if len(facts) == 0 {
		lines = appendModelDetailNote(lines, "No other details for this model.", inner)
	}
	return lines
}

func (m *Picker) reasoningFacts(r modelRow) [][2]string {
	levels := m.effortLevelsFor(r)
	chosen := m.rowEffort(r)
	selected := ReasoningEffort(chosen, r.model.DefaultEffort, m.rowProfileEffort(r))
	marks := make([]string, len(levels))
	for i, level := range levels {
		marks[i] = m.formatEffortLevelMark(r, level, chosen, selected)
	}
	reasoning := [][2]string{
		{"reasoning", m.effortDescription(r)},
		{"source", m.effortSource(r)},
		{"levels", strings.Join(marks, chrome.DefaultStyles.Decor.Render(" · "))},
	}
	if ProfileEffort(m.rowProfileEffort(r)) {
		action := "ctrl+t use model default"
		if chosen == "default" {
			action = "ctrl+t use profile (" + m.names.ReasoningName(m.rowProfileEffort(r)) + ")"
		}
		reasoning = append(reasoning, [2]string{"defaults", action})
	}
	return reasoning
}

func (m *Picker) formatEffortLevelMark(r modelRow, level, chosen, selected string) string {
	label := m.effortLevelLabel(r, level, chosen)
	if level == selected || level == "inherit" && selected == "" {
		return chrome.BrandInk(1).Bold(true).Render(label)
	}
	return chrome.DefaultStyles.Faint.Render(label)
}

func (m *Picker) effortLevelLabel(r modelRow, level, chosen string) string {
	if level == "inherit" {
		return "Provider default"
	}
	label := m.names.ReasoningName(level)
	defaultLevel := m.defaultLevel(r)
	supportedDefault := level == defaultLevel && r.model.DefaultEffortSource == "albedo" &&
		(chosen == "default" || !ProfileEffort(m.rowProfileEffort(r)))
	if !slices.Contains(r.model.Efforts, level) && !supportedDefault {
		return label + " (unsupported)"
	}
	if level == defaultLevel {
		return label + " (default)"
	}
	return label
}

func appendModelDetailNote(lines []string, text string, inner int) []string {
	for _, line := range widgets.WrapText(text, inner, 3) {
		lines = append(lines, chrome.DefaultStyles.Faint.Render(line))
	}
	return lines
}

func (m *Picker) footer(render chrome.FooterRenderer, width int) string {
	if m.confirm.Asking() {
		return m.confirm.RenderFooter(render, width, m.errMsg)
	}
	right, urgent := m.footerStatus()
	return render(width, m.footerHints(), right, urgent)
}

func (m *Picker) footerHints() []chrome.Hint {
	if m.editing {
		return []chrome.Hint{{Key: "enter", Does: "save"}, {Key: "esc", Does: "cancel"}}
	}
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}}
	if !m.switching {
		hints = append(hints, chrome.Hint{Key: "enter", Does: "use model"})
	}
	hints = append(hints, chrome.Hint{Key: chrome.HorizontalKeys, Does: "reasoning"}, chrome.Hint{Key: "ctrl+s", Does: "save reasoning"})
	if r, ok := m.highlighted(); ok {
		hints = append(hints, m.highlightedRowHints(r)...)
	}
	return append(hints, chrome.Hint{Key: "esc", Does: "back"})
}

func (m *Picker) highlightedRowHints(r modelRow) []chrome.Hint {
	var hints []chrome.Hint
	if m.rowEffort(r) != "inherit" {
		hints = append(hints, chrome.Hint{Key: "ctrl+x", Does: "inherit"})
	}
	if ProfileEffort(m.rowProfileEffort(r)) {
		target := "model default"
		if m.rowEffort(r) == "default" {
			target = "profile default"
		}
		hints = append(hints, chrome.Hint{Key: "ctrl+t", Does: target})
	}
	if raisable(r.model) {
		label := "raise limit"
		if r.model.Raised {
			label = "lower limit"
		}
		hints = append(hints, chrome.Hint{Key: "tab", Does: label})
	}
	if m.compactable(r) {
		hints = append(hints, chrome.Hint{Key: "ctrl+e", Does: "edit"})
	}
	return hints
}

func (m *Picker) footerStatus() (string, bool) {
	loading, count := 0, 0
	for _, c := range m.catalogs {
		if c.loading {
			loading++
		}
		count += len(c.models)
	}
	switch {
	case m.switching:
		return chrome.DefaultStyles.Busy.Render("switching…"), true
	case m.saving != nil:
		return chrome.DefaultStyles.Busy.Render("saving…"), true
	case m.errMsg != "":
		return chrome.DefaultStyles.Error.Render(m.errMsg), true
	case loading > 0:
		return chrome.DefaultStyles.Faint.Render(fmt.Sprintf("%d of %d profiles listed…", len(m.catalogs)-loading, len(m.catalogs))), false
	default:
		right := chrome.DefaultStyles.Faint.Render(widgets.Counted(count, "model")) + chrome.DefaultStyles.Decor.Render(" · ") +
			chrome.DefaultStyles.Faint.Render(widgets.Counted(len(m.catalogs), "profile"))
		return right, false
	}
}

func (m *Picker) Keys(width int, render chrome.FooterRenderer) string {
	if m.confirm.Asking() {
		return render(width, m.confirm.Hints(""), "", false)
	}
	return m.footer(render, width)
}
