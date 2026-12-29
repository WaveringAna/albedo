package transfer

import (
	"cmp"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/tui/chat/transcript"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// checklistKey settles a key on the checklist: ↑↓ moves between finishing
// and later, enter does the highlighted one, esc is later.
func (q *Question) checklistKey(msg tea.KeyPressMsg) cdChoice {
	switch msg.String() {
	case "up", "down", "ctrl+p", "ctrl+n", "tab", "shift+tab":
		q.later = !q.later
	case "enter":
		if q.later {
			return cdLater
		}
		return cdFinish
	case "esc", "ctrl+c":
		return cdLater
	}
	return cdNothing
}

// tried says a finish was attempted and did not complete, so each binding
// shows how it went.
func (q *Question) tried() bool {
	if q.finishFailure() != "" {
		return true
	}
	for _, b := range q.move.Bindings {
		if b.Status != "" && b.Status != "pending" {
			return true
		}
	}
	return false
}

// checklistView draws the box for a move in its checklist: what finishing
// disarms here, then finish or later.
func (q *Question) checklistView(width, height int) []string {
	outer := widgets.DialogWidth(width)
	if width >= 80 {
		outer = 76 // room for a webhook's address on one line
	}
	inner := outer - 6
	host := chrome.SingleLine(q.host())
	face := chrome.DefaultStyles.Agent.Render(chrome.ConnectingFace(host, q.frame))
	var head, tail []string
	wrap := func(rows *[]string, style func(...string) string, text string) {
		for line := range strings.SplitSeq(ansi.Wrap(transcript.PlainText(text), inner, " "), "\n") {
			*rows = append(*rows, style(line))
		}
	}
	head = append(head, "")
	if _, path := daemon.SplitLocation(q.place()); path != "" {
		wrap(&head, chrome.DefaultStyles.Muted.Render, q.place())
	}
	var keys []chrome.Hint
	var bindings, compact [][]string
	switch q.phase {
	case cdMoving:
		head = append(head, chrome.DefaultStyles.Muted.Render("reading the move to "+host)+" "+face)
		keys = []chrome.Hint{{Key: "esc", Does: "hide"}}
	case cdFailed:
		wrap(&head, chrome.DefaultStyles.Error.Render, q.failure)
		keys = []chrome.Hint{{Key: "enter", Does: "retry"}, {Key: "esc", Does: "close"}}
	case cdAsking, cdChecklist, cdFinishing, cdAttaching:
		intro := "Live on " + host + " now; this copy still runs until the move finishes."
		if len(q.move.Bindings) == 0 {
			intro += " Nothing here fires on its own."
		} else {
			intro += " Finishing disarms what still fires here:"
		}
		wrap(&head, unstyled, intro)
		head = append(head, "")
		for _, b := range q.listedBindings() {
			bindings = append(bindings, q.bindingRows(b, inner, false))
			compact = append(compact, q.bindingRows(b, inner, true))
		}
		notes := q.noteRows(host, inner, len(bindings) > 0)
		bindings = append(bindings, notes...)
		compact = append(compact, notes...)
		if len(bindings) > 0 {
			tail = append(tail, "")
		}
		if failure := q.finishFailure(); failure != "" {
			wrap(&tail, chrome.DefaultStyles.Error.Render, failure)
			tail = append(tail, "")
		}
		tail, keys = q.checklistChoices(tail, face)
	}
	tail = append(tail, "")
	q.mouseHints = keys
	hints := cdKeys(keys)
	tail = append(tail, strings.Repeat(" ", max(0, inner-ansi.StringWidth(hints)))+hints, "")
	room := height - 2 - len(head) - len(tail)
	if len(slices.Concat(bindings...)) > room {
		bindings = compact
	}
	return fitCDFrame(head, append(fitBindings(bindings, room), tail...), outer, height)
}

// noteRows are the notes the target gave when it went live, such as a
// webhook to give a secret there, so they are read before finishing rather
// than after. Each note is one group for fitBindings; the first carries the
// heading.
func (q *Question) noteRows(host string, inner int, afterBindings bool) [][]string {
	var groups [][]string
	for i, note := range q.move.Lost {
		var rows []string
		if i == 0 {
			if afterBindings {
				rows = append(rows, "")
			}
			rows = append(rows, chrome.DefaultStyles.Muted.Render("notes from "+host))
		}
		for j, line := range strings.Split(ansi.Wrap(transcript.PlainText(note), max(1, inner-2), " "), "\n") {
			lead := "  "
			if j == 0 {
				lead = chrome.DefaultStyles.Faint.Render("· ")
			}
			rows = append(rows, lead+line)
		}
		groups = append(groups, rows)
	}
	return groups
}

// listedBindings are the move's bindings in the order the checklist lists
// them: once a finish was tried, the failed ones first, so a short screen
// still shows them.
func (q *Question) listedBindings() []daemon.MoveBinding {
	bindings := q.move.Bindings
	if q.tried() {
		bindings = slices.Clone(bindings)
		slices.SortStableFunc(bindings, func(a, b daemon.MoveBinding) int {
			return cmp.Compare(bindingRank(a.Status), bindingRank(b.Status))
		})
	}
	return bindings
}

func bindingRank(status string) int {
	switch status {
	case "failed":
		return 0
	case "disarmed":
		return 2
	}
	return 1
}

// finishFailure is why the last finish did not complete, if it did not.
func (q *Question) finishFailure() string { return cmp.Or(q.failure, q.refusal().Detail) }

// checklistChoices adds the two lines, or what replaced them, to rows and
// returns them with the keys under the box.
func (q *Question) checklistChoices(rows []string, face string) ([]string, []chrome.Hint) {
	switch q.phase {
	case cdFinishing:
		return append(rows, chrome.DefaultStyles.Muted.Render("disarming and finishing")+" "+face), []chrome.Hint{{Key: "esc", Does: "hide"}}
	case cdAttaching:
		return append(rows, chrome.DefaultStyles.Success.Render("moved")+chrome.DefaultStyles.Muted.Render(" · opening it on "+chrome.SingleLine(q.host()))+" "+face), []chrome.Hint{{Key: "esc", Does: "hide"}}
	case cdAsking, cdMoving, cdChecklist, cdFailed:
	}
	finish, verb := "disarm all and finish the move", "finish"
	switch {
	case q.tried():
		finish, verb = "retry: disarm the rest and finish", "retry"
	case len(q.move.Bindings) == 0:
		finish = "finish the move"
	}
	line := func(selected bool, label string) string {
		if selected {
			return chrome.DefaultStyles.Prompt.Render("› " + label)
		}
		return chrome.DefaultStyles.Muted.Render("  " + label)
	}
	rows = append(rows, line(!q.later, finish), line(q.later, "later"))
	if q.later {
		verb = "later"
	}
	return rows, []chrome.Hint{{Key: "enter", Does: verb}, {Key: "esc", Does: "later"}}
}

// bindingRows is one binding as the checklist lists it: its kind and label,
// what it does, a webhook's old and new address, and once a finish was
// tried, whether it was disarmed. compact leaves only the kind and label.
func (q *Question) bindingRows(b daemon.MoveBinding, inner int, compact bool) []string {
	mark := chrome.DefaultStyles.Faint.Render("· ")
	if q.tried() {
		switch b.Status {
		case "disarmed":
			mark = chrome.DefaultStyles.Success.Render("✓ ")
		case "failed":
			mark = chrome.DefaultStyles.Error.Render("✗ ")
		}
	}
	const indent = 12 // the mark, the kind and a gap
	pad := strings.Repeat(" ", indent)
	var rows []string
	hang := func(first string, style func(...string) string, text string) {
		for i, line := range strings.Split(ansi.Wrap(transcript.PlainText(text), max(1, inner-indent), " "), "\n") {
			lead := pad
			if i == 0 {
				lead = first
			}
			rows = append(rows, lead+style(line))
		}
	}
	hang(mark+chrome.DefaultStyles.Muted.Render(fmt.Sprintf("%-10s", chrome.SingleLine(b.Kind))), unstyled, b.Label)
	if compact {
		return rows
	}
	if b.Detail != "" && b.Detail != b.Label {
		hang(pad, chrome.DefaultStyles.Faint.Render, b.Detail)
	}
	oldURL, newURL := chrome.Text(b.OldURL), chrome.Text(b.NewURL)
	switch {
	case newURL != "":
		hang(pad, chrome.DefaultStyles.Faint.Render, "re-point its sender")
		if oldURL != "" {
			hang(pad, chrome.DefaultStyles.Faint.Render, "from "+oldURL)
		}
		hang(pad, unstyled, "to   "+newURL)
	case oldURL != "":
		hang(pad, chrome.DefaultStyles.Faint.Render, "senders post to "+oldURL)
	}
	if failure := chrome.Text(b.Error); b.Status == "failed" && failure != "" {
		hang(pad, chrome.DefaultStyles.Error.Render, failure)
	}
	return rows
}

// unstyled is text in the terminal's own ink, for where a style is asked for.
func unstyled(s ...string) string { return strings.Join(s, "") }

// fitBindings lays the bindings' rows into room rows, whole bindings only,
// and says how many more there are when some do not fit.
func fitBindings(bindings [][]string, room int) []string {
	var rows []string
	for i, b := range bindings {
		left := len(bindings) - i - 1
		need := len(b)
		if left > 0 {
			need++ // the line saying how many more
		}
		if len(rows)+need > room {
			return append(rows, chrome.DefaultStyles.Faint.Render(fmt.Sprintf("  … and %d more", len(bindings)-i)))
		}
		rows = append(rows, b...)
	}
	return rows
}
