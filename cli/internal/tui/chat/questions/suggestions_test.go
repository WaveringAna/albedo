package questions

import (
	"errors"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

func suggestionSet(states ...string) daemon.QuestionSet {
	question := daemon.QuestionItem{ID: "start", Label: "Start", Question: "Pick any.", Multi: true}
	for i, state := range states {
		question.Options = append(question.Options, daemon.QuestionOption{
			Label: "Work " + string(rune('A'+i)),
			Start: &daemon.SuggestedStart{Task: "brief", Model: "claude/opus", State: state},
		})
	}
	return daemon.QuestionSet{ID: "q_s", Title: "Suggested sessions", Status: "open", Questions: []daemon.QuestionItem{question}}
}

func TestSuggestionKeyStartsOnceUntilTheSetIsReadAgain(t *testing.T) {
	var dock Dock
	dock.applySets([]daemon.QuestionSet{suggestionSet("started", "ready", "failed")}, false, false)

	if act := dock.HandleKey(tea.KeyPressMsg{Code: '2', Text: "2"}); act != Start {
		t.Fatalf("a digit asked for %v, want a start", act)
	}
	if decision, ok := dock.BeginDecision(); !ok || decision != (Decision{SetID: "q_s", Index: 1}) {
		t.Fatalf("start named %+v %v", decision, ok)
	}
	if _, ok := dock.BeginDecision(); ok {
		t.Fatal("a repeated key started the session twice")
	}
	dock.cursor = 0
	if _, ok := dock.BeginDecision(); ok {
		t.Fatal("a started suggestion started again")
	}
	dock.cursor = 2
	if _, ok := dock.BeginDecision(); !ok {
		t.Fatal("a failed suggestion cannot be tried again")
	}
}

func TestTypingOverSuggestionsReturnsToTheComposer(t *testing.T) {
	var dock Dock
	dock.applySets([]daemon.QuestionSet{suggestionSet("ready", "started")}, false, false)
	if act := dock.HandleKey(tea.KeyPressMsg{Code: 'h', Text: "h"}); act != Compose || dock.Focused() {
		t.Fatalf("typing asked for %v with the dock focused=%v", act, dock.Focused())
	}
	if row := ansi.Strip(strings.Join(dock.StowedRows(80), "")); !strings.Contains(row, "1/2 started") {
		t.Fatalf("stowed row %q does not count the started sessions", row)
	}
}

func press(dock *Dock, keys ...tea.KeyPressMsg) (last Action) {
	for _, key := range keys {
		last = dock.HandleKey(key)
	}
	return last
}

func typed(text string) (keys []tea.KeyPressMsg) {
	for _, r := range text {
		keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	return keys
}

func TestSuggestionNoteGoesWithEachDecision(t *testing.T) {
	for name, tc := range map[string]struct {
		key  tea.KeyPressMsg
		want Action
	}{
		"start":     {tea.KeyPressMsg{Code: tea.KeyEnter}, Start},
		"decline":   {tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl}, Decline},
		"note only": {tea.KeyPressMsg{Code: tea.KeyTab}, SendNote},
	} {
		t.Run(name, func(t *testing.T) {
			var dock Dock
			dock.applySets([]daemon.QuestionSet{suggestionSet("ready", "ready")}, false, false)
			press(&dock, tea.KeyPressMsg{Code: tea.KeyDown}, tea.KeyPressMsg{Code: tea.KeySpace, Text: " "})
			// A digit in a note is text, not a choice.
			press(&dock, typed("only 1 test")...)
			if act := press(&dock, tc.key); act != tc.want {
				t.Fatalf("asked for %v, want %v", act, tc.want)
			}
			want := Decision{SetID: "q_s", Index: 1, Note: "only 1 test"}
			if decision, ok := dock.BeginDecision(); !ok || decision != want {
				t.Fatalf("decided %+v %v, want %+v", decision, ok, want)
			}
			dock.Decided(want, errors.New("refused"))
			dock.applySets([]daemon.QuestionSet{suggestionSet("ready", "ready")}, false, false)
			if decision, _ := dock.BeginDecision(); decision != want {
				t.Fatalf("a refused decision lost its note: %+v", decision)
			}
		})
	}
}

func TestNoteStandsBesideAnAnswerOrAlone(t *testing.T) {
	set := daemon.QuestionSet{ID: "q", Status: "open", Questions: []daemon.QuestionItem{{
		ID: "m", Question: "Backfill now?", Options: []daemon.QuestionOption{{Label: "Yes"}, {Label: "No"}},
	}}}
	for name, tc := range map[string]struct {
		pick []tea.KeyPressMsg
		want []string
	}{
		"with a choice": {typed("1"), []string{"Yes"}},
		"alone":         {nil, []string{}},
	} {
		t.Run(name, func(t *testing.T) {
			var dock Dock
			dock.applySets([]daemon.QuestionSet{set}, false, false)
			press(&dock, tc.pick...)
			press(&dock, typed("4")...) // the row after the two options and the own answer
			press(&dock, typed("not on CI")...)
			if act := press(&dock, tea.KeyPressMsg{Code: tea.KeyEnter}); act != Submit {
				t.Fatalf("enter asked for %v, want submit", act)
			}
			answer, _ := dock.BuildPayload(set)["m"].(questionOptionAnswer)
			if answer.Note != "not on CI" || answer.Custom != "" || !slices.Equal(answer.Selected, tc.want) {
				t.Fatalf("sent %+v", answer)
			}
		})
	}
}
