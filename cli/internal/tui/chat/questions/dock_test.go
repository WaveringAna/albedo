// Dock tests exercise input, selection and draft transitions without a daemon.
package questions

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"
)

func sampleQuestionSet(blocking bool) daemon.QuestionSet {
	return daemon.QuestionSet{
		ID:       "q_01",
		Title:    "CLI auth design",
		Blocking: blocking,
		Status:   "open",
		Revision: 1,
		Questions: []daemon.QuestionItem{
			{
				ID:          "auth",
				Label:       "Auth",
				Question:    "Which auth flow should we use for the CLI?",
				Recommended: []int64{0},
				Options: []daemon.QuestionOption{
					{Label: "Device code", Description: "Works headless over SSH; polls token endpoint"},
					{Label: "Local callback", Description: "One-click browser redirect on localhost"},
					{Label: "Manual paste", Description: "Zero local HTTP server"},
				},
			},
			{
				ID:          "scopes",
				Label:       "Scopes",
				Question:    "Which optional capabilities should this grant include?",
				Multi:       true,
				Recommended: []int64{0, 1},
				Options: []daemon.QuestionOption{
					{Label: "Read sessions", Description: "List and attach to existing sessions"},
					{Label: "Manage webhooks", Description: "Create and rotate session webhooks"},
				},
			},
			{
				ID:          "notes",
				Label:       "Notes",
				Question:    "Any constraints to keep in mind?",
				Placeholder: "optional notes…",
			},
		},
	}
}

func TestQuestionDockSingleMultiCustomAndBlank(t *testing.T) {
	var dock Dock
	set := sampleQuestionSet(true)
	dock.applySets([]daemon.QuestionSet{set}, false, false)

	if !dock.Focused() {
		t.Fatal("blocking question set should focus immediately")
	}

	// Pick option 1 via digit key, then enter to advance to question 2.
	dock.HandleKey(tea.KeyPressMsg{Code: '1', Text: "1"})
	if act := dock.HandleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != None {
		t.Fatalf("expected advance on multi-question set, got %v", act)
	}
	if dock.qIdx != 1 {
		t.Fatalf("expected qIdx 1, got %d", dock.qIdx)
	}

	// Multi-select: toggle 1 and 2, then add custom text on row 3.
	dock.HandleKey(tea.KeyPressMsg{Code: '1', Text: "1"})
	dock.HandleKey(tea.KeyPressMsg{Code: '2', Text: "2"})
	dock.HandleKey(tea.KeyPressMsg{Code: '3', Text: "3"})
	for _, r := range "extra" {
		dock.HandleKey(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	if act := dock.HandleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != None {
		t.Fatalf("expected advance to question 3, got %v", act)
	}
	if dock.qIdx != 2 {
		t.Fatalf("expected qIdx 2, got %d", dock.qIdx)
	}

	// Leave question 3 blank and press enter -> review tab, then enter -> submit.
	if act := dock.HandleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != None || !dock.review {
		t.Fatalf("expected review tab, got act=%v review=%v", act, dock.review)
	}
	if act := dock.HandleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != Submit {
		t.Fatalf("expected submit from review tab, got %v", act)
	}

	payload := dock.BuildPayload(set)
	authAns, ok := payload["auth"].(questionOptionAnswer)
	if !ok || len(authAns.Selected) != 1 || authAns.Selected[0] != "Device code" {
		t.Fatalf("unexpected auth payload: %#v", payload["auth"])
	}
	scopesAns, ok := payload["scopes"].(questionOptionAnswer)
	if !ok || len(scopesAns.Selected) != 2 || scopesAns.Custom != "extra" {
		t.Fatalf("unexpected scopes payload: %#v", payload["scopes"])
	}
	if payload["notes"] != nil {
		t.Fatalf("expected nil for blank notes question, got %#v", payload["notes"])
	}
}

func TestQuestionDockAsyncDoesNotStealFocusWhileTyping(t *testing.T) {
	var dock Dock
	dock.applySets([]daemon.QuestionSet{sampleQuestionSet(false)}, true, false)

	if dock.Focused() || !dock.stowed {
		t.Fatal("async question arriving while typing in composer must stow cleanly")
	}
	rows := dock.StowedRows(90)
	if len(rows) != 1 || !strings.Contains(rows[0], "CLI auth design") || !strings.Contains(rows[0], "0/3") {
		t.Fatalf("unexpected stowed row: %q", rows)
	}
}

// TestQuestionDockTypedTextIsNeverACommand types runs of letters and
// punctuation at every question of generated sets. A character must never
// answer or dismiss the set, whichever row the cursor is on, and must land in
// that question's own answer.
func TestQuestionDockTypedTextIsNeverACommand(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		set := daemon.QuestionSet{ID: "q", Blocking: true, Status: "open", Revision: 1}
		for i := range rapid.IntRange(1, 4).Draw(t, "questions") {
			item := daemon.QuestionItem{ID: string(rune('a' + i)), Label: "L", Question: "?"}
			for range rapid.IntRange(0, 6).Draw(t, "options") {
				item.Options = append(item.Options, daemon.QuestionOption{Label: "opt"})
			}
			item.Multi = rapid.Bool().Draw(t, "multi")
			set.Questions = append(set.Questions, item)
		}
		var dock Dock
		dock.applySets([]daemon.QuestionSet{set}, false, false)
		for at := range set.Questions {
			dock.qIdx, dock.typing, dock.review = at, false, false
			dock.cursor = rapid.IntRange(0, len(set.Questions[at].Options)).Draw(t, "cursor")
			typed := rapid.StringOfN(rapid.RuneFrom([]rune("sdeqxyn[]?!-é界")), 1, 12, -1).Draw(t, "typed")
			for _, r := range typed {
				if act := dock.HandleKey(tea.KeyPressMsg{Code: r, Text: string(r)}); act != None {
					t.Fatalf("typing %q at question %d gave action %v", typed, at, act)
				}
			}
			if dock.qIdx != at || dock.review {
				t.Fatalf("typing %q moved off question %d", typed, at)
			}
			if got := dock.draftFor(set.ID, set.Questions[at].ID).custom; got != typed {
				t.Fatalf("typed %q, draft holds %q", typed, got)
			}
		}
	})
}

func TestQuestionDockDismissPasteAndRefusal(t *testing.T) {
	var dock Dock
	set := sampleQuestionSet(true)
	dock.applySets([]daemon.QuestionSet{set}, false, false)

	// A Paste becomes one line in the own-answer row, replacing the pick.
	dock.HandleKey(tea.KeyPressMsg{Code: '1', Text: "1"})
	dock.Paste("device code\nover ssh")
	if got := dock.formatAnswer(set.ID, set.Questions[0]); got != "device code over ssh" || !dock.typing {
		t.Fatalf("Paste gave %q, typing=%v", got, dock.typing)
	}
	// A long own answer wraps instead of running off the row.
	dock.Paste(strings.Repeat("word ", 30))
	for _, row := range dock.DockRows(40, 40) {
		if strings.Contains(row, "…") && strings.Contains(row, "word") {
			t.Fatalf("own answer was cut: %q", row)
		}
	}
	if act := dock.HandleKey(tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl}); act != Dismiss {
		t.Fatalf("ctrl+d should dismiss while typing, got %v", act)
	}
}

func TestQuestionDockStowPreservesDraftsAndEscExitsTyping(t *testing.T) {
	var dock Dock
	set := sampleQuestionSet(true)
	dock.applySets([]daemon.QuestionSet{set}, false, false)

	// Enter custom typing on option row 4.
	dock.HandleKey(tea.KeyPressMsg{Code: '4', Text: "4"})
	if !dock.typing {
		t.Fatal("expected typing mode on custom row")
	}
	for _, r := range "pkce" {
		dock.HandleKey(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	// First Esc leaves typing mode without stowing.
	dock.HandleKey(tea.KeyPressMsg{Code: tea.KeyEscape})
	if dock.typing || dock.stowed {
		t.Fatalf("first esc should exit typing only: typing=%v stowed=%v", dock.typing, dock.stowed)
	}
	// Second Esc stows dock while keeping draft.
	dock.HandleKey(tea.KeyPressMsg{Code: tea.KeyEscape})
	if !dock.stowed {
		t.Fatal("second esc should stow dock")
	}
	if got := dock.formatAnswer(set.ID, set.Questions[0]); got != "pkce" {
		t.Fatalf("draft lost on stow: got %q", got)
	}
}

func TestQuestionDockSingleQuestionSubmitsDirectly(t *testing.T) {
	var dock Dock
	single := daemon.QuestionSet{
		ID:       "q_single",
		Title:    "Migration",
		Blocking: true,
		Status:   "open",
		Revision: 1,
		Questions: []daemon.QuestionItem{
			{
				ID:       "m",
				Label:    "Mode",
				Question: "Backfill or lazy?",
				Options: []daemon.QuestionOption{
					{Label: "Backfill"},
					{Label: "Lazy"},
				},
			},
		},
	}
	dock.applySets([]daemon.QuestionSet{single}, false, false)
	dock.HandleKey(tea.KeyPressMsg{Code: '2', Text: "2"})
	if act := dock.HandleKey(tea.KeyPressMsg{Code: tea.KeyEnter}); act != Submit {
		t.Fatalf("single question enter should submit directly, got %v", act)
	}
}
