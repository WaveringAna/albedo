// Package questions implements the interactive question dock.
package questions

import (
	"cmp"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/tui/chat/transcript"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

type questionDraft struct {
	selected  []int
	custom    string
	useCustom bool
	// note goes with the answer, or alone when nothing is chosen.
	note string
}

type Dock struct {
	sets   []daemon.QuestionSet
	drafts map[string]map[string]*questionDraft
	setIdx int
	qIdx   int
	cursor int
	review bool
	typing bool
	// noting says that what is typed goes to the note.
	noting     bool
	stowed     bool
	submitting bool
	errMsg     string
	reqGen     int64
}

// BeginLoad invalidates earlier question reads before starting a new one.
func (d *Dock) BeginLoad() int64 {
	d.reqGen++
	return d.reqGen
}

func (d *Dock) Loaded(sets []daemon.QuestionSet, requestGen int64, err error, composerBusy, forceOpen bool) bool {
	if requestGen < d.reqGen || err != nil {
		return false
	}
	d.applySets(sets, composerBusy, forceOpen)
	return true
}

func (d *Dock) Settled(err error) {
	d.submitting = false
	if err != nil {
		d.errMsg = err.Error()
	}
}

func (d *Dock) BeginSubmission() *daemon.QuestionSet {
	set := d.activeSet()
	if set == nil {
		return nil
	}
	d.submitting, d.errMsg = true, ""
	return set
}

// Show reopens a stowed question, returning whether there was one to Show.
func (d *Dock) Show() bool {
	if !d.HasOpen() {
		return false
	}
	d.stowed = false
	return true
}

func (d *Dock) ShowStowed() bool {
	if !d.stowed {
		return false
	}
	return d.Show()
}

func (d *Dock) activeSet() *daemon.QuestionSet {
	if len(d.sets) == 0 {
		return nil
	}
	if d.setIdx < 0 || d.setIdx >= len(d.sets) {
		d.setIdx = 0
	}
	return &d.sets[d.setIdx]
}

func (d *Dock) HasOpen() bool {
	return len(d.sets) > 0
}

// Asking is the first open question that needs an answer, or "". Suggested
// sessions can wait.
func (d *Dock) Asking() string {
	for i := range d.sets {
		if !suggests(&d.sets[i]) {
			return d.sets[i].Questions[0].Question
		}
	}
	return ""
}

func (d *Dock) Focused() bool {
	return len(d.sets) > 0 && !d.stowed
}

func (d *Dock) draftFor(setID, qID string) *questionDraft {
	if d.drafts == nil {
		d.drafts = map[string]map[string]*questionDraft{}
	}
	byQ, ok := d.drafts[setID]
	if !ok {
		byQ = map[string]*questionDraft{}
		d.drafts[setID] = byQ
	}
	dr, ok := byQ[qID]
	if !ok {
		dr = &questionDraft{}
		byQ[qID] = dr
	}
	return dr
}

func (d *Dock) isAnswered(setID string, q daemon.QuestionItem) bool {
	dr := d.draftFor(setID, q.ID)
	if len(q.Options) == 0 {
		return strings.TrimSpace(dr.custom) != ""
	}
	if strings.TrimSpace(dr.note) != "" {
		return true
	}
	if q.Multi {
		return len(dr.selected) > 0 || strings.TrimSpace(dr.custom) != ""
	}
	return len(dr.selected) > 0 || (dr.useCustom && strings.TrimSpace(dr.custom) != "")
}

func (d *Dock) answeredCount(set daemon.QuestionSet) int {
	n := 0
	for _, q := range set.Questions {
		if d.isAnswered(set.ID, q) {
			n++
		}
	}
	return n
}

func (d *Dock) formatAnswer(setID string, q daemon.QuestionItem) string {
	dr := d.draftFor(setID, q.ID)
	choice := formatChoice(q, dr)
	note := strings.TrimSpace(dr.note)
	switch {
	case note == "" || len(q.Options) == 0:
		return choice
	case choice == "":
		return "note: " + note
	default:
		return choice + " · note: " + note
	}
}

func formatChoice(q daemon.QuestionItem, dr *questionDraft) string {
	if len(q.Options) == 0 {
		return strings.TrimSpace(dr.custom)
	}
	if q.Multi {
		var parts []string
		for _, idx := range dr.selected {
			if idx >= 0 && idx < len(q.Options) {
				parts = append(parts, q.Options[idx].Label)
			}
		}
		if c := strings.TrimSpace(dr.custom); c != "" {
			parts = append(parts, fmt.Sprintf("%q", c))
		}
		return strings.Join(parts, ", ")
	}
	if dr.useCustom && strings.TrimSpace(dr.custom) != "" {
		return strings.TrimSpace(dr.custom)
	}
	if len(dr.selected) > 0 && dr.selected[0] >= 0 && dr.selected[0] < len(q.Options) {
		return q.Options[dr.selected[0]].Label
	}
	return ""
}

type questionOptionAnswer struct {
	Selected []string `json:"selected"`
	Custom   string   `json:"custom"`
	Note     string   `json:"note"`
}

//nolint:forbidigo // daemon.ChatClient.AnswerQuestions requires map[string]any for polymorphic JSON answers
func (d *Dock) BuildPayload(set daemon.QuestionSet) map[string]any {
	out := make(map[string]any, len(set.Questions)) //nolint:forbidigo // daemon.ChatClient.AnswerQuestions requires map[string]any for polymorphic JSON answers
	for _, question := range set.Questions {
		draft := d.draftFor(set.ID, question.ID)
		if len(question.Options) == 0 {
			if custom := strings.TrimSpace(draft.custom); custom != "" {
				out[question.ID] = custom
			} else {
				out[question.ID] = nil
			}
			continue
		}
		if answer, ok := buildOptionAnswer(question, draft); ok {
			out[question.ID] = answer
		} else {
			out[question.ID] = nil
		}
	}
	return out
}

func buildOptionAnswer(question daemon.QuestionItem, draft *questionDraft) (questionOptionAnswer, bool) {
	answer, chosen := buildChoice(question, draft)
	answer.Note = strings.TrimSpace(draft.note)
	return answer, chosen || answer.Note != ""
}

func buildChoice(question daemon.QuestionItem, draft *questionDraft) (questionOptionAnswer, bool) {
	none := questionOptionAnswer{Selected: []string{}}
	if question.Multi {
		selected := make([]string, 0, len(draft.selected))
		for _, idx := range draft.selected {
			if idx >= 0 && idx < len(question.Options) {
				selected = append(selected, question.Options[idx].Label)
			}
		}
		custom := strings.TrimSpace(draft.custom)
		if len(selected) == 0 && custom == "" {
			return none, false
		}
		return questionOptionAnswer{Selected: selected, Custom: custom}, true
	}
	switch {
	case draft.useCustom && strings.TrimSpace(draft.custom) != "":
		return questionOptionAnswer{Selected: []string{}, Custom: strings.TrimSpace(draft.custom)}, true
	case len(draft.selected) > 0 && draft.selected[0] >= 0 && draft.selected[0] < len(question.Options):
		return questionOptionAnswer{Selected: []string{question.Options[draft.selected[0]].Label}, Custom: ""}, true
	default:
		return none, false
	}
}

// applySets merges fresh open sets from the daemon, preserving local drafts
// for sets still open and deciding whether to open or stow newly arrived sets.
func (d *Dock) applySets(sets []daemon.QuestionSet, composerBusy, forceOpen bool) {
	hadOpen := len(d.sets) > 0
	var activeID string
	if cur := d.activeSet(); cur != nil {
		activeID = cur.ID
	}
	prevIDs := make(map[string]bool, len(d.sets))
	for _, set := range d.sets {
		prevIDs[set.ID] = true
	}

	d.sets = sets
	d.submitting = false
	if len(sets) == 0 {
		d.resetEmptySets()
		return
	}

	newAny, newBlocking := d.pruneDrafts(sets, prevIDs)
	d.selectActiveSet(sets, activeID)
	d.updateSetVisibility(hadOpen, newAny, newBlocking, composerBusy, forceOpen)
}

func (d *Dock) resetEmptySets() {
	d.errMsg = ""
	d.setIdx, d.qIdx, d.cursor = 0, 0, 0
	d.review, d.stowed = false, false
	d.stopTyping()
	d.drafts = nil
}

func (d *Dock) pruneDrafts(sets []daemon.QuestionSet, prevIDs map[string]bool) (newAny, newBlocking bool) {
	alive := make(map[string]bool, len(sets))
	for _, set := range sets {
		alive[set.ID] = true
		if !prevIDs[set.ID] {
			newAny = true
			if set.Blocking {
				newBlocking = true
			}
		}
	}
	for id := range d.drafts {
		if !alive[id] {
			delete(d.drafts, id)
		}
	}
	return newAny, newBlocking
}

func (d *Dock) selectActiveSet(sets []daemon.QuestionSet, activeID string) {
	// Keep active set selection when it is still open; otherwise move to first.
	d.setIdx = 0
	if activeID != "" {
		if idx := slices.IndexFunc(sets, func(set daemon.QuestionSet) bool { return set.ID == activeID }); idx >= 0 {
			d.setIdx = idx
		}
	}
	cur := d.activeSet()
	// A refused answer reloads the sets; its error stays beside the set it is about.
	if cur == nil || cur.ID != activeID {
		d.errMsg = ""
	}
	if cur != nil && d.qIdx >= len(cur.Questions) {
		d.qIdx, d.cursor = 0, 0
		d.review = false
		d.stopTyping()
	}
}

func (d *Dock) stopTyping() { d.typing, d.noting = false, false }

func (d *Dock) updateSetVisibility(hadOpen, newAny, newBlocking, composerBusy, forceOpen bool) {
	switch {
	case forceOpen:
		d.stowed = false
	case newBlocking:
		// Blocking questions always take focus cleanly.
		d.stowed = false
		// Focus the newly arrived blocking set if we weren't already answering one.
		if !hadOpen {
			d.qIdx, d.cursor, d.review = 0, 0, false
			d.stopTyping()
		}
	case !hadOpen && newAny:
		// Async arrival: never steal keystrokes if user is typing in composer.
		d.stowed = composerBusy
		d.qIdx, d.cursor, d.review = 0, 0, false
		d.stopTyping()
	}
}

func (d *Dock) toggleOption(setID string, q daemon.QuestionItem, idx int) {
	if idx < 0 || idx >= len(q.Options) {
		return
	}
	dr := d.draftFor(setID, q.ID)
	if q.Multi {
		if pos := slices.Index(dr.selected, idx); pos >= 0 {
			dr.selected = slices.Delete(dr.selected, pos, pos+1)
		} else {
			dr.selected = append(dr.selected, idx)
			slices.Sort(dr.selected)
		}
		return
	}
	if len(dr.selected) == 1 && dr.selected[0] == idx && !dr.useCustom {
		dr.selected = nil
	} else {
		dr.selected = []int{idx}
		dr.useCustom = false
	}
}

// Action says what a key press on the Focused dock asks ChatModel to do.
type Action int

const (
	None Action = iota
	Submit
	Dismiss
	Quit
	// Start asks for the suggested session BeginDecision names.
	Start
	// Compose hands the key to the composer, which the dock has uncovered.
	Compose
	// Decline and SendNote ask for the reply BeginReply names.
	Decline
	SendNote
)

// typeText appends typed or pasted text to the note when it is open, and
// otherwise to the question's own-answer field.
func (d *Dock) typeText(q daemon.QuestionItem, dr *questionDraft, text string) {
	if d.noting {
		dr.note += text
		return
	}
	dr.custom += text
	if !q.Multi && len(q.Options) > 0 {
		dr.useCustom = true
		dr.selected = nil
	}
}

// Paste puts pasted text in the current question's own-answer field. The field
// is one line, so line breaks become spaces.
func (d *Dock) Paste(text string) {
	set := d.activeSet()
	if set == nil || d.submitting || d.review || d.qIdx < 0 || d.qIdx >= len(set.Questions) {
		return
	}
	text = strings.Join(strings.Fields(text), " ")
	if text == "" {
		return
	}
	d.errMsg = ""
	if suggests(set) {
		if d.noting {
			d.suggestionDraft(set).note += text
		}
		return
	}
	q := set.Questions[d.qIdx]
	if len(q.Options) > 0 && !d.noting {
		d.cursor = len(q.Options)
		d.typing = true
	}
	d.typeText(q, d.draftFor(set.ID, q.ID), text)
}

func (d *Dock) switchSet(delta int) {
	if len(d.sets) < 2 {
		return
	}
	d.setIdx = (d.setIdx + delta + len(d.sets)) % len(d.sets)
	d.qIdx, d.cursor, d.review = 0, 0, false
	d.stopTyping()
}

func (d *Dock) HandleKey(msg tea.KeyPressMsg) Action {
	set := d.activeSet()
	if set == nil {
		return None
	}
	key := msg.String()
	if key == "ctrl+c" {
		return Quit
	}
	if d.submitting {
		return None
	}
	d.errMsg = ""
	if suggests(set) {
		return d.handleSuggestionKey(msg, key, set)
	}
	return d.handleQuestionKey(msg, key, set)
}

func (d *Dock) handleQuestionKey(msg tea.KeyPressMsg, key string, set *daemon.QuestionSet) Action {
	total := len(set.Questions)

	switch key {
	case "ctrl+enter", "alt+enter":
		return Submit
	case "ctrl+d":
		return Dismiss
	case "esc":
		if d.typing && !d.review && len(set.Questions[d.qIdx].Options) > 0 {
			d.stopTyping()
			return None
		}
		d.stopTyping()
		d.stowed = true
		return None
	}

	if d.review {
		return d.handleReviewKey(key, total)
	}

	if d.qIdx < 0 || d.qIdx >= total {
		d.qIdx = 0
	}
	q := set.Questions[d.qIdx]
	dr := d.draftFor(set.ID, q.ID)
	freeOnly := len(q.Options) == 0

	// Typing a free-text answer, or an own answer beside the options.
	if freeOnly || d.typing {
		return d.handleTypingKey(msg, key, q, dr, total, freeOnly)
	}

	return d.handleOptionKey(msg, key, set, q, dr, total)
}

func (d *Dock) handleReviewKey(key string, total int) Action {
	switch key {
	case "enter":
		return Submit
	case "left", "shift+tab":
		d.review = false
		d.qIdx = max(0, total-1)
		d.cursor = 0
	case "[":
		d.switchSet(-1)
	case "]":
		d.switchSet(1)
	}
	return None
}

func (d *Dock) handleTypingKey(msg tea.KeyPressMsg, key string, q daemon.QuestionItem, dr *questionDraft, total int, freeOnly bool) Action {
	switch key {
	case "tab":
		d.stopTyping()
		d.stepTab(total, 1)
	case "shift+tab":
		d.stopTyping()
		d.stepTab(total, -1)
	case "up", "down":
		// Leaves a field beside the options for the row above or below it.
		if !freeOnly {
			d.stopTyping()
			d.moveCursor(q, key == "down")
		}
	case "enter":
		return d.advance(total)
	case "backspace", "ctrl+h":
		d.backspaceCustom(q, dr, freeOnly)
	case "ctrl+u":
		d.clearText(q, dr, freeOnly)
	case "left", "right":
		d.leaveEmptyField(dr, key == "right", total)
	default:
		if msg.Text != "" {
			d.typeText(q, dr, msg.Text)
		}
	}
	return None
}

func (d *Dock) clearText(q daemon.QuestionItem, dr *questionDraft, freeOnly bool) {
	if d.noting {
		dr.note = ""
		return
	}
	dr.custom = ""
	if !q.Multi && !freeOnly {
		dr.useCustom = false
	}
}

func dropLast(text string) string {
	runes := []rune(text)
	return string(runes[:max(0, len(runes)-1)])
}

// leaveEmptyField moves to the next or previous question, unless the field
// holds text.
func (d *Dock) leaveEmptyField(dr *questionDraft, forward bool, total int) {
	text, delta := dr.custom, -1
	if d.noting {
		text = dr.note
	}
	if text != "" {
		return
	}
	if forward {
		delta = 1
	}
	d.stopTyping()
	d.stepTab(total, delta)
}

func (d *Dock) backspaceCustom(q daemon.QuestionItem, dr *questionDraft, freeOnly bool) {
	if d.noting {
		dr.note = dropLast(dr.note)
		return
	}
	if dr.custom == "" {
		return
	}
	dr.custom = dropLast(dr.custom)
	if !q.Multi && !freeOnly {
		dr.useCustom = strings.TrimSpace(dr.custom) != ""
	}
}

func (d *Dock) handleOptionKey(msg tea.KeyPressMsg, key string, set *daemon.QuestionSet, q daemon.QuestionItem, dr *questionDraft, total int) Action {
	switch key {
	case "down", "ctrl+n":
		d.moveCursor(q, true)
	case "up", "ctrl+p":
		d.moveCursor(q, false)
	case "right", "tab":
		d.stepTab(total, 1)
	case "left", "shift+tab":
		d.stepTab(total, -1)
	case "space":
		if d.cursor < len(q.Options) {
			d.toggleOption(set.ID, q, d.cursor)
		} else {
			d.openField(q, d.cursor)
		}
	case "enter":
		return d.handleOptionEnter(q, dr, total)
	default:
		d.handleOptionDefaultKey(msg, key, set, q, dr)
	}
	return None
}

// moveCursor walks the options, then the own-answer row, then the note.
func (d *Dock) moveCursor(q daemon.QuestionItem, down bool) {
	rows := len(q.Options) + 2
	if down {
		d.cursor = (d.cursor + 1) % rows
	} else {
		d.cursor = (d.cursor - 1 + rows) % rows
	}
}

// openField starts typing in the own-answer row or the note.
func (d *Dock) openField(q daemon.QuestionItem, row int) {
	d.cursor, d.typing, d.noting = row, true, row > len(q.Options)
}

func (d *Dock) handleOptionEnter(q daemon.QuestionItem, dr *questionDraft, total int) Action {
	if d.cursor >= len(q.Options) {
		d.openField(q, d.cursor)
		return None
	}
	if !q.Multi {
		dr.selected = []int{d.cursor}
		dr.useCustom = false
	}
	return d.advance(total)
}

func (d *Dock) handleOptionDefaultKey(msg tea.KeyPressMsg, key string, set *daemon.QuestionSet, q daemon.QuestionItem, dr *questionDraft) {
	switch {
	case len(key) == 1 && key[0] >= '1' && key[0] <= '9':
		idx := int(key[0] - '1')
		if idx < len(q.Options) {
			d.cursor = idx
			d.toggleOption(set.ID, q, idx)
		} else if idx <= len(q.Options)+1 {
			d.openField(q, idx)
		}
	case len(d.sets) > 1 && key == "[":
		d.switchSet(-1)
	case len(d.sets) > 1 && key == "]":
		d.switchSet(1)
	case msg.Text != "":
		// Any other character starts an own answer, so no letter is a command.
		d.openField(q, len(q.Options))
		d.typeText(q, dr, msg.Text)
	}
}

func (d *Dock) stepTab(total, delta int) {
	if total <= 1 {
		return
	}
	if delta > 0 {
		if d.qIdx < total-1 {
			d.qIdx++
		} else {
			d.review = true
		}
		d.cursor = 0
		return
	}
	if d.qIdx > 0 {
		d.qIdx--
		d.cursor = 0
	}
}

func (d *Dock) advance(total int) Action {
	d.stopTyping()
	if total <= 1 {
		return Submit
	}
	d.stepTab(total, 1)
	return None
}

func (d *Dock) heading(set daemon.QuestionSet) string {
	if set.Title != "" {
		return set.Title
	}
	if len(set.Questions) == 1 {
		return "Question"
	}
	return fmt.Sprintf("%d questions", len(set.Questions))
}

// StowedRows draws the one-line bar shown above the composer while the open
// question set is hidden.
func (d *Dock) StowedRows(width int) []string {
	set := d.activeSet()
	if set == nil || !d.stowed || width <= 0 {
		return nil
	}
	meta := fmt.Sprintf(" · %d/%d", d.answeredCount(*set), len(set.Questions))
	if suggests(set) {
		meta = fmt.Sprintf(" · %d/%d started", startedCount(set), len(set.Questions[0].Options))
	}
	if len(d.sets) > 1 {
		meta += fmt.Sprintf(" · +%d", len(d.sets)-1)
	}
	left := chrome.DefaultStyles.Agent.Render("? ") +
		chrome.DefaultStyles.Bold.Render(d.heading(*set)) +
		chrome.DefaultStyles.Faint.Render(meta)
	if set.Blocking {
		left += chrome.DefaultStyles.Faint.Render(" · ") + chrome.DefaultStyles.Warning.Render("waiting")
	}
	right := chrome.KeyHints(chrome.Hint{Key: "tab", Does: "open"})
	gap := width - ansi.StringWidth(left) - ansi.StringWidth(right)
	if gap < 2 {
		return []string{ansi.Truncate(left, width, "…")}
	}
	return []string{left + strings.Repeat(" ", gap) + right}
}

// entryRows wraps typed text after lead, hanging later rows under the first,
// and ends with the cursor when typing.
func entryRows(lead, text string, width int, typing, bold bool) []string {
	indent := ansi.StringWidth(lead)
	// One cell stays free for the cursor.
	lines := transcript.WrapOrChunkLine(text, max(8, width-indent-1))
	rows := make([]string, 0, len(lines))
	for i, line := range lines {
		if bold {
			line = chrome.DefaultStyles.Bold.Render(line)
		}
		if i == 0 {
			rows = append(rows, lead+line)
		} else {
			rows = append(rows, strings.Repeat(" ", indent)+line)
		}
	}
	if typing {
		rows[len(rows)-1] += chrome.DefaultStyles.Cursor.Render(" ")
	}
	return rows
}

// DockRows draws the question dock, which takes the composer's place.
func (d *Dock) DockRows(width, termHeight int) []string {
	set := d.activeSet()
	if set == nil || d.stowed || width <= 0 {
		return nil
	}
	narrow := width < 64
	compact := termHeight > 0 && termHeight < 22
	if suggests(set) {
		return d.suggestionRows(set, width, narrow || compact)
	}
	return d.questionRows(set, width, narrow, compact)
}

func (d *Dock) questionRows(set *daemon.QuestionSet, width int, narrow, compact bool) []string {
	total := len(set.Questions)

	rows := make([]string, 0, 14)
	rows = append(rows, "", d.dockHeaderRow(set, width))
	if total > 1 {
		rows = append(rows, d.dockTabStripRow(set, width, narrow))
	}

	next := chrome.Hint{Key: "enter", Does: "next"}
	if total == 1 {
		next.Does = "send"
	}

	if d.review {
		rows = append(rows, d.dockReviewRows(set, width)...)
		return append(rows, d.dockHintRows(set, width, chrome.Hint{Key: "enter", Does: "send"}, chrome.Hint{Key: "←", Does: "back"})...)
	}

	q := set.Questions[d.qIdx]
	dr := d.draftFor(set.ID, q.ID)
	rows = append(rows, "")
	for _, line := range transcript.WrapOrChunkLine(q.Question, max(12, width-2)) {
		rows = append(rows, "  "+line)
	}

	if len(q.Options) == 0 {
		rows = append(rows, dockFreeAnswerRows(q, dr, width)...)
		if total == 1 {
			return append(rows, d.dockHintRows(set, width, next)...)
		}
		return append(rows, d.dockHintRows(set, width, next, chrome.Hint{Key: "tab", Does: "questions"})...)
	}

	rows = append(rows, d.dockOptionRows(q, dr, width, narrow, compact)...)
	rows = append(rows, d.dockCustomAnswerRows(q, dr, width)...)
	rows = append(rows, d.dockNoteRows(q, dr, width)...)

	var list []chrome.Hint
	if !d.typing {
		// Picks an option without sending, so a note can be added to it.
		list = append(list, chrome.Hint{Key: "space", Does: "pick"})
	}
	list = append(list, next)
	switch {
	case total == 1:
	case d.typing:
		list = append(list, chrome.Hint{Key: "tab", Does: "questions"})
	default:
		list = append(list, chrome.Hint{Key: "←→", Does: "questions"})
	}
	return append(rows, d.dockHintRows(set, width, list...)...)
}

func (d *Dock) dockHeaderRow(set *daemon.QuestionSet, width int) string {
	title := d.heading(*set)
	if len(d.sets) > 1 {
		title = fmt.Sprintf("%s (%d/%d)", title, d.setIdx+1, len(d.sets))
	}
	badge := ""
	switch {
	case d.submitting:
		badge = chrome.DefaultStyles.Muted.Render("sending…")
	case set.Blocking:
		badge = chrome.DefaultStyles.Warning.Render("waiting")
	}
	head := chrome.DefaultStyles.Agent.Render("? ") + chrome.DefaultStyles.Bold.Render(title)
	if gap := width - ansi.StringWidth(head) - ansi.StringWidth(badge); badge != "" && gap >= 2 {
		head += strings.Repeat(" ", gap) + badge
	}
	return ansi.Truncate(head, width, "…")
}

func (d *Dock) dockTabStripRow(set *daemon.QuestionSet, width int, narrow bool) string {
	total := len(set.Questions)
	if narrow {
		line := fmt.Sprintf("  ✓/%d · Review", total)
		if !d.review && d.qIdx < total {
			line = fmt.Sprintf("  %d/%d · %s", d.qIdx+1, total, set.Questions[d.qIdx].Label)
		}
		return chrome.DefaultStyles.Muted.Render(ansi.Truncate(line, width, "…"))
	}
	var parts []string
	for i, q := range set.Questions {
		mark := chrome.DefaultStyles.Faint.Render("○")
		if d.isAnswered(set.ID, q) {
			mark = chrome.DefaultStyles.Success.Render("●")
		}
		label := fmt.Sprintf(" %d %s ", i+1, q.Label)
		if !d.review && i == d.qIdx {
			parts = append(parts, chrome.DefaultStyles.Selected.Bold(true).Render(label)+mark)
		} else {
			parts = append(parts, chrome.DefaultStyles.Muted.Render(label)+mark)
		}
	}
	revLabel := " ✓ Review "
	if d.review {
		parts = append(parts, chrome.DefaultStyles.Selected.Bold(true).Render(revLabel))
	} else {
		parts = append(parts, chrome.DefaultStyles.Faint.Render(revLabel))
	}
	return ansi.Truncate("  "+strings.Join(parts, " "), width, "…")
}

func (d *Dock) dockHintRows(set *daemon.QuestionSet, width int, list ...chrome.Hint) []string {
	out := []string{}
	if d.errMsg != "" {
		out = append(out, chrome.DefaultStyles.Error.Render(ansi.Truncate("  "+d.errMsg, width, "…")))
	}
	if len(set.Questions) == 1 || d.review {
		dismiss := chrome.Hint{Key: "ctrl+d", Does: "dismiss"}
		if suggests(set) {
			dismiss.Does = "dismiss all"
		}
		list = append(list, dismiss)
	}
	esc := chrome.Hint{Key: "esc", Does: "hide"}
	if d.typing && !d.review && len(set.Questions[d.qIdx].Options) > 0 {
		esc.Does = "options"
	}
	list = append(list, esc)
	if len(d.sets) > 1 {
		list = append(list, chrome.Hint{Key: "[ ]", Does: "sets"})
	}
	return append(out, "", ansi.Truncate(chrome.KeyHints(list...), width, "…"))
}

func (d *Dock) dockReviewRows(set *daemon.QuestionSet, width int) []string {
	rows := []string{""}
	for _, q := range set.Questions {
		val := chrome.DefaultStyles.Faint.Render("—")
		if ans := d.formatAnswer(set.ID, q); ans != "" {
			val = ans
		}
		line := "  " + chrome.DefaultStyles.Faint.Render(fmt.Sprintf("%-12s ", q.Label)) + val
		rows = append(rows, ansi.Truncate(line, width, "…"))
	}
	return rows
}

func dockFreeAnswerRows(q daemon.QuestionItem, dr *questionDraft, width int) []string {
	lead := chrome.DefaultStyles.Prompt.Render("› ")
	if dr.custom == "" {
		placeholder := q.Placeholder
		if placeholder == "" {
			placeholder = "Your answer…"
		}
		return []string{ansi.Truncate(lead+chrome.DefaultStyles.Cursor.Render(" ")+chrome.DefaultStyles.Faint.Render(placeholder), width, "…")}
	}
	return entryRows(lead, dr.custom, width, true, false)
}

func questionOptionGlyph(multi, chosen bool) string {
	if multi {
		if chosen {
			return "[✓]"
		}
		return "[ ]"
	}
	if chosen {
		return "●"
	}
	return "○"
}

func (d *Dock) dockOptionRows(q daemon.QuestionItem, dr *questionDraft, width int, narrow, compact bool) []string {
	var rows []string
	for i, opt := range q.Options {
		Focused := d.cursor == i && !d.typing
		chosen := slices.Contains(dr.selected, i) && (q.Multi || !dr.useCustom)
		glyph := questionOptionGlyph(q.Multi, chosen)
		glyphStyled := chrome.DefaultStyles.Faint.Render(glyph)
		if chosen {
			glyphStyled = chrome.DefaultStyles.Success.Render(glyph)
		}
		lead := "  "
		if Focused {
			lead = chrome.DefaultStyles.Prompt.Render("› ")
		}
		recTag := ""
		if slices.Contains(q.Recommended, int64(i)) {
			recTag = " " + chrome.DefaultStyles.Agent.Render("★")
		}
		label := opt.Label
		if Focused {
			label = chrome.DefaultStyles.Bold.Render(label)
		}
		line := fmt.Sprintf("%s%d. %s %s%s", lead, i+1, glyphStyled, label, recTag)
		rows = append(rows, ansi.Truncate(line, width, "…"))
		if opt.Description != "" && !narrow && !compact {
			indent := strings.Repeat(" ", 6+ansi.StringWidth(glyph))
			rows = append(rows, chrome.DefaultStyles.Faint.Render(ansi.Truncate(indent+opt.Description, width, "…")))
		}
	}
	return rows
}

func (d *Dock) dockNoteRows(q daemon.QuestionItem, dr *questionDraft, width int) []string {
	row := len(q.Options) + 1
	focused := d.cursor == row
	lead := "  "
	if focused {
		lead = chrome.DefaultStyles.Prompt.Render("› ")
	}
	mark := chrome.DefaultStyles.Faint.Render("+")
	if dr.note != "" {
		mark = chrome.DefaultStyles.Success.Render("+")
	}
	lead = fmt.Sprintf("%s%d. %s ", lead, row+1, mark)
	return fieldRows(lead, dr.note, "Add a note, with or without an answer…", width, d.noting, focused)
}

// fieldRows draws a one-line field, or its placeholder while it is empty.
func fieldRows(lead, text, placeholder string, width int, typing, bold bool) []string {
	if text != "" {
		return entryRows(lead, text, width, typing, bold)
	}
	cursor := ""
	if typing {
		cursor = chrome.DefaultStyles.Cursor.Render(" ")
	}
	return []string{ansi.Truncate(lead+cursor+chrome.DefaultStyles.Faint.Render(placeholder), width, "…")}
}

func (d *Dock) dockCustomAnswerRows(q daemon.QuestionItem, dr *questionDraft, width int) []string {
	customIdx := len(q.Options)
	typing := d.typing && !d.noting
	customFocused := d.cursor == customIdx || typing
	customChosen := (q.Multi && strings.TrimSpace(dr.custom) != "") || (!q.Multi && dr.useCustom)
	glyph := questionOptionGlyph(q.Multi, customChosen)
	glyphStyled := chrome.DefaultStyles.Faint.Render(glyph)
	if customChosen {
		glyphStyled = chrome.DefaultStyles.Success.Render(glyph)
	}
	lead := "  "
	if customFocused {
		lead = chrome.DefaultStyles.Prompt.Render("› ")
	}
	lead = fmt.Sprintf("%s%d. %s ", lead, customIdx+1, glyphStyled)
	return fieldRows(lead, dr.custom, cmp.Or(q.Placeholder, "Something else…"), width, typing, customFocused)
}
