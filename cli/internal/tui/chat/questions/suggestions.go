package questions

import (
	"cmp"
	"fmt"
	"strconv"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

const (
	startStarting = "starting"
	startStarted  = "started"
	startFailed   = "failed"
	startDeclined = "declined"
)

// suggests reports whether the set offers sessions to start. The daemon puts
// them in one question and never mixes them with ordinary options.
func suggests(set *daemon.QuestionSet) bool {
	return set != nil && len(set.Questions) == 1 && len(set.Questions[0].Options) > 0 && set.Questions[0].Options[0].Start != nil
}

func startedCount(set *daemon.QuestionSet) int {
	n := 0
	for _, option := range set.Questions[0].Options {
		if option.Start != nil && option.Start.State == startStarted {
			n++
		}
	}
	return n
}

// Suggesting reports whether the focused dock offers sessions and no note is
// open, so typed text has no place in it.
func (d *Dock) Suggesting() bool { return d.Focused() && !d.noting && suggests(d.activeSet()) }

// Stow folds the dock to its row above the composer.
func (d *Dock) Stow() { d.stowed = true }

// Decision names the suggestion under the cursor and the note written for it.
type Decision struct {
	SetID string
	Index int
	Note  string
}

// BeginDecision takes the suggestion under the cursor and its note to start
// it or reply about it. It marks the suggestion as busy until the next read of
// the sets, so a repeated key does not ask twice.
func (d *Dock) BeginDecision() (Decision, bool) {
	set := d.activeSet()
	if !suggests(set) || d.cursor < 0 || d.cursor >= len(set.Questions[0].Options) {
		return Decision{}, false
	}
	start := set.Questions[0].Options[d.cursor].Start
	if start == nil || start.State == startStarting || start.State == startStarted {
		return Decision{}, false
	}
	start.State = startStarting
	d.noting = false
	return Decision{SetID: set.ID, Index: d.cursor, Note: strings.TrimSpace(d.suggestionDraft(set).note)}, true
}

// Decided drops the note of a decision the daemon took. A refused one keeps
// it, so it can be sent again.
func (d *Dock) Decided(decision Decision, err error) {
	if err == nil && decision.SetID != "" {
		d.draftFor(decision.SetID, strconv.Itoa(decision.Index)).note = ""
	}
}

// suggestionDraft holds the note for the suggestion under the cursor.
func (d *Dock) suggestionDraft(set *daemon.QuestionSet) *questionDraft {
	return d.draftFor(set.ID, strconv.Itoa(d.cursor))
}

// handleSuggestionNoteKey edits the note under the focused suggestion.
func (d *Dock) handleSuggestionNoteKey(msg tea.KeyPressMsg, key string, set *daemon.QuestionSet) Action {
	draft := d.suggestionDraft(set)
	switch key {
	case "esc", "up", "down":
		d.noting = false
	case "enter":
		return Start
	case "tab":
		if strings.TrimSpace(draft.note) != "" {
			return SendNote
		}
	case "ctrl+x":
		return Decline
	case "backspace", "ctrl+h":
		draft.note = dropLast(draft.note)
	case "ctrl+u":
		draft.note = ""
	default:
		draft.note += msg.Text
	}
	return None
}

func (d *Dock) handleSuggestionKey(msg tea.KeyPressMsg, key string, set *daemon.QuestionSet) Action {
	if d.noting {
		return d.handleSuggestionNoteKey(msg, key, set)
	}
	count := len(set.Questions[0].Options)
	switch key {
	case "space":
		state := set.Questions[0].Options[min(d.cursor, count-1)].Start.State
		d.noting = state != startStarting && state != startStarted
	case "ctrl+x":
		return Decline
	case "esc":
		d.stowed = true
	case "ctrl+d":
		return Dismiss
	case "down", "ctrl+n", "tab":
		d.cursor = (d.cursor + 1) % count
	case "up", "ctrl+p", "shift+tab":
		d.cursor = (d.cursor - 1 + count) % count
	case "enter":
		return Start
	case "[":
		d.switchSet(-1)
	case "]":
		d.switchSet(1)
	default:
		return d.handleSuggestionText(msg, key, count)
	}
	return None
}

// handleSuggestionText starts the suggestion a digit names, and hands any
// other text to the composer.
func (d *Dock) handleSuggestionText(msg tea.KeyPressMsg, key string, count int) Action {
	if len(key) == 1 && key[0] >= '1' && int(key[0]-'0') <= count {
		d.cursor = int(key[0] - '1')
		return Start
	}
	if msg.Text == "" {
		return None
	}
	d.stowed = true
	return Compose
}

func (d *Dock) suggestionRows(set *daemon.QuestionSet, width int, terse bool) []string {
	rows := []string{"", d.dockHeaderRow(set, width), ""}
	for i, option := range set.Questions[0].Options {
		if option.Start != nil {
			rows = append(rows, d.suggestionRow(set, i, width, terse)...)
		}
	}
	if d.noting {
		return append(rows, "", ansi.Truncate(chrome.KeyHints(
			chrome.Hint{Key: "enter", Does: "start with it"},
			chrome.Hint{Key: "tab", Does: "just send it"},
			chrome.Hint{Key: "ctrl+x", Does: "dismiss with it"},
			chrome.Hint{Key: "esc", Does: "back"},
		), width, "…"))
	}
	return append(rows, d.dockHintRows(set, width,
		chrome.Hint{Key: "enter", Does: "start"},
		chrome.Hint{Key: "space", Does: "note"},
		chrome.Hint{Key: "ctrl+x", Does: "dismiss"},
		chrome.Hint{Key: chrome.VerticalKeys, Does: "select"},
	)...)
}

// suggestionRow draws one suggestion: its name and state, what the person
// needs to know about it, and the note written for it.
func (d *Dock) suggestionRow(set *daemon.QuestionSet, i, width int, terse bool) []string {
	const indent = "       "
	option := set.Questions[0].Options[i]
	start, focused := option.Start, d.cursor == i
	lead, name := "  ", option.Label
	if focused {
		lead, name = chrome.DefaultStyles.Prompt.Render("› "), chrome.DefaultStyles.Bold.Render(name)
	}
	row := fmt.Sprintf("%s%d. %s %s", lead, i+1, suggestionGlyph(start.State), name)
	if note := suggestionNote(start.State); note != "" {
		row += chrome.DefaultStyles.Faint.Render(" · " + note)
	}
	rows := []string{ansi.Truncate(row, width, "…")}
	detail := func(style lipgloss.Style, text string) {
		text = strings.Join(strings.Fields(text), " ")
		rows = append(rows, style.Render(ansi.Truncate(indent+text, width, "…")))
	}
	if start.State == startFailed {
		detail(chrome.DefaultStyles.Error, cmp.Or(strings.TrimSpace(start.Error), "it did not start"))
	} else if option.Description != "" && !terse {
		detail(chrome.DefaultStyles.Faint, option.Description)
	}
	if start.Note != "" {
		detail(chrome.DefaultStyles.Faint, "your note: "+start.Note)
	}
	// What the key starts, shown for the one it would start.
	if focused {
		detail(chrome.DefaultStyles.Muted, startSettings(start))
	}
	noting := focused && d.noting
	if note := d.draftFor(set.ID, strconv.Itoa(i)).note; note != "" || noting {
		field := indent + chrome.DefaultStyles.Success.Render("+") + " "
		rows = append(rows, fieldRows(field, note, "Anything to add?", width, noting, false)...)
	}
	return rows
}

func suggestionGlyph(state string) string {
	switch state {
	case startStarted:
		return chrome.DefaultStyles.Success.Render("✓")
	case startStarting:
		return chrome.DefaultStyles.Muted.Render("◌")
	case startFailed:
		return chrome.DefaultStyles.Error.Render("!")
	case startDeclined:
		return chrome.DefaultStyles.Faint.Render("×")
	default:
		return chrome.DefaultStyles.Faint.Render("○")
	}
}

func suggestionNote(state string) string {
	switch state {
	case startStarted:
		return "started"
	case startStarting:
		return "starting…"
	case startFailed:
		return "failed, enter tries again"
	case startDeclined:
		return "dismissed"
	default:
		return ""
	}
}

// startSettings names the model, its effort and tier, and where it runs.
func startSettings(start *daemon.SuggestedStart) string {
	parts := []string{start.Model}
	if start.Effort != nil {
		parts = append(parts, *start.Effort)
	}
	if start.Tier != nil {
		parts = append(parts, *start.Tier)
	}
	if start.Cwd != "" {
		parts = append(parts, chrome.HomePath(start.Cwd))
	}
	if start.Worktree {
		parts = append(parts, "new worktree")
	}
	return strings.Join(parts, " · ")
}
