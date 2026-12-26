package questions

import (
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
	if set, index, ok := dock.BeginStart(); !ok || set != "q_s" || index != 1 {
		t.Fatalf("start named %q %d %v", set, index, ok)
	}
	if _, _, ok := dock.BeginStart(); ok {
		t.Fatal("a repeated key started the session twice")
	}
	dock.cursor = 0
	if _, _, ok := dock.BeginStart(); ok {
		t.Fatal("a started suggestion started again")
	}
	dock.cursor = 2
	if _, _, ok := dock.BeginStart(); !ok {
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
