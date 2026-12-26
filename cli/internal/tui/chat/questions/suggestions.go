package questions

import (
	"cmp"
	"fmt"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

const (
	startStarting = "starting"
	startStarted  = "started"
	startFailed   = "failed"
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

// Suggesting reports whether the focused dock offers sessions, which take no
// typed answer.
func (d *Dock) Suggesting() bool { return d.Focused() && suggests(d.activeSet()) }

// Stow folds the dock to its row above the composer.
func (d *Dock) Stow() { d.stowed = true }

// BeginStart marks the suggestion under the cursor as starting until the next
// read of the sets, so a repeated key does not ask twice. It answers the set
// and the suggestion's index.
func (d *Dock) BeginStart() (setID string, index int, ok bool) {
	set := d.activeSet()
	if !suggests(set) || d.cursor < 0 || d.cursor >= len(set.Questions[0].Options) {
		return "", 0, false
	}
	start := set.Questions[0].Options[d.cursor].Start
	if start == nil || start.State == startStarting || start.State == startStarted {
		return "", 0, false
	}
	start.State = startStarting
	return set.ID, d.cursor, true
}

func (d *Dock) handleSuggestionKey(msg tea.KeyPressMsg, key string, set *daemon.QuestionSet) Action {
	count := len(set.Questions[0].Options)
	switch key {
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
		if len(key) == 1 && key[0] >= '1' && int(key[0]-'0') <= count {
			d.cursor = int(key[0] - '1')
			return Start
		}
		if msg.Text != "" {
			d.stowed = true
			return Compose
		}
	}
	return None
}

func (d *Dock) suggestionRows(set *daemon.QuestionSet, width int, terse bool) []string {
	rows := []string{"", d.dockHeaderRow(set, width), ""}
	for i, option := range set.Questions[0].Options {
		if option.Start == nil {
			continue
		}
		focused := d.cursor == i
		lead, name := "  ", option.Label
		if focused {
			lead, name = chrome.DefaultStyles.Prompt.Render("› "), chrome.DefaultStyles.Bold.Render(name)
		}
		row := fmt.Sprintf("%s%d. %s %s", lead, i+1, suggestionGlyph(option.Start.State), name)
		if note := suggestionNote(option.Start.State); note != "" {
			row += chrome.DefaultStyles.Faint.Render(" · " + note)
		}
		rows = append(rows, ansi.Truncate(row, width, "…"))
		const indent = "       "
		if option.Start.State == startFailed {
			reason := cmp.Or(strings.Join(strings.Fields(option.Start.Error), " "), "it did not start")
			rows = append(rows, chrome.DefaultStyles.Error.Render(ansi.Truncate(indent+reason, width, "…")))
		} else if option.Description != "" && !terse {
			rows = append(rows, chrome.DefaultStyles.Faint.Render(ansi.Truncate(indent+option.Description, width, "…")))
		}
		// What the key starts, shown for the one it would start.
		if focused {
			rows = append(rows, chrome.DefaultStyles.Muted.Render(ansi.Truncate(indent+startSettings(option.Start), width, "…")))
		}
	}
	return append(rows, d.dockHintRows(set, width,
		chrome.Hint{Key: "enter", Does: "start"},
		chrome.Hint{Key: chrome.VerticalKeys, Does: "select"},
	)...)
}

func suggestionGlyph(state string) string {
	switch state {
	case startStarted:
		return chrome.DefaultStyles.Success.Render("✓")
	case startStarting:
		return chrome.DefaultStyles.Muted.Render("◌")
	case startFailed:
		return chrome.DefaultStyles.Error.Render("!")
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
