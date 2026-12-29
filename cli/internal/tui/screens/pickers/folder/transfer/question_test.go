package transfer

import (
	"fmt"
	"strconv"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
)

var (
	keyEnter = tea.KeyPressMsg{Code: tea.KeyEnter}
	keyEsc   = tea.KeyPressMsg{Code: tea.KeyEscape}
	keyDown  = tea.KeyPressMsg{Code: tea.KeyDown}
	keyUp    = tea.KeyPressMsg{Code: tea.KeyUp}
)

func TestCDQuestionHighlightsYesOnlyWhenTheTargetCanTakeIt(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	if q.yes || q.key(keyEnter) != cdChooseNo {
		t.Fatal("while checking, enter must do no")
	}
	q.checked(daemon.TransferPreflight{Available: true}, nil)
	if !q.yes || q.key(keyEnter) != cdChooseYes {
		t.Fatal("an available target highlights yes")
	}
	if q.key(keyDown); q.yes || q.key(keyEnter) != cdChooseNo {
		t.Fatal("↓ moves to no")
	}

	refused := newCDQuestion("a", cdShotTarget, nil)
	refused.checked(daemon.TransferPreflight{Reason: new("protocol mismatch")}, nil)
	for _, key := range []tea.KeyPressMsg{keyUp, keyDown} {
		if refused.key(key); refused.yes {
			t.Fatal("↑↓ must skip an unavailable yes")
		}
	}
	if refused.key(keyEnter) != cdChooseNo {
		t.Fatal("no still works when yes is unavailable")
	}
}

func TestCDQuestionKeepsAHighlightMovedBeforeThePreflightAnswered(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	q.key(keyDown)
	q.checked(daemon.TransferPreflight{Available: true}, nil)
	if q.yes {
		t.Fatal("the answer moved the highlight from under a key already pressed")
	}
}

func TestCDQuestionIgnoresStrayKeysAndEscChangesNothing(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	q.checked(daemon.TransferPreflight{Available: true}, nil)
	for _, key := range []tea.KeyPressMsg{{Code: tea.KeyExtended, Text: "y"}, {Code: tea.KeyExtended, Text: "n"}, {Code: tea.KeySpace}} {
		if q.key(key) != cdNothing || !q.yes {
			t.Fatalf("%q answered the question", key.String())
		}
	}
	if q.key(keyEsc) != cdClose {
		t.Fatal("esc must close")
	}
	q.phase = cdMoving
	if q.key(keyEnter) != cdNothing || q.key(keyEsc) != cdHide {
		t.Fatal("while moving only esc acts, and it hides")
	}
	q.phase = cdFailed
	if q.key(keyEnter) != cdChooseYes || q.key(keyEsc) != cdClose {
		t.Fatal("a failure retries on enter and closes on esc")
	}
}

func TestCDQuestionPicksATargetProfileForEachSessionThatNeedsOne(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	q.checked(cdShotPicks(2), nil)
	if !q.yes || q.profiles["a"] != "bedrock" || q.profiles["c"] != "opencode-zen" || len(q.profiles) != 2 {
		t.Fatalf("each pick must default to its first alternative, on yes: %v", q.profiles)
	}
	// yes, bedrock, vertex, opencode-zen, no
	q.key(keyDown)
	q.key(keyDown)
	if q.yes || q.option != 2 || q.key(keyEnter) != cdNothing || q.profiles["a"] != "vertex" {
		t.Fatalf("enter on a profile line must pick it and do nothing else: option %d, %v", q.option, q.profiles)
	}
	q.key(keyDown)
	if q.key(keyDown); q.option != 0 || q.yes || q.key(keyEnter) != cdChooseNo {
		t.Fatal("↓ past the last profile line reaches no")
	}
	if q.key(keyDown); !q.yes || q.key(keyEnter) != cdChooseYes {
		t.Fatal("↓ from no wraps to yes")
	}
	if q.key(keyUp); q.yes || q.option != 0 {
		t.Fatal("↑ from yes wraps to no")
	}
	if q.key(keyUp); q.option != 3 {
		t.Fatalf("↑ from no reaches the last profile line, at %d", q.option)
	}
	if q.key(keyEsc) != cdClose {
		t.Fatal("esc must close from a profile line")
	}
}

func TestCDQuestionWithPicksFitsAShortScreen(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	q.checked(cdShotPicks(2), nil)
	box := q.View(70, 20)
	text := ansi.Strip(strings.Join(box, "\n"))
	for _, want := range []string{"no claude profile; run it there on", "vertex", "opencode-zen", "no", "enter move"} {
		if !strings.Contains(text, want) {
			t.Fatalf("a %d-row box lacks %q:\n%s", len(box), want, text)
		}
	}
	if len(box) > 20 {
		t.Fatalf("the box is %d rows on a 20-row screen:\n%s", len(box), text)
	}
	q.key(keyUp)
	q.key(keyUp)
	box = q.View(90, 16)
	text = ansi.Strip(strings.Join(box, "\n"))
	if len(box) > 16 || !strings.Contains(text, cdShotTarget) || !strings.Contains(text, "› ● opencode-zen") || !strings.Contains(text, "enter pick") {
		t.Fatalf("the move destination, current profile and keys must fit in 16 rows:\n%s", text)
	}
}

func TestCDQuestionWithoutAnAlternativeShowsWhyAndOffersOnlyNo(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	reason := "vassago has no claude profile: sign in there first"
	q.checked(daemon.TransferPreflight{Reason: new(reason), RunsThere: []daemon.RunsThere{{SessionID: "a", Profile: "claude", Reason: new(reason)}}}, nil)
	if q.key(keyDown); q.yes || q.option != 0 || q.profiles != nil || q.key(keyEnter) != cdChooseNo {
		t.Fatal("an unavailable move must offer only no")
	}
	if box := ansi.Strip(strings.Join(q.View(120, 30), "\n")); !strings.Contains(box, "sign in there first") {
		t.Fatalf("the box does not say why:\n%s", box)
	}
}

func TestCDQuestionMovesASessionTheTargetCannotRunYet(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	reason := "vassago has no claude profile"
	unfit := func(id string) daemon.RunsThere {
		return daemon.RunsThere{SessionID: id, Profile: "claude", Reason: new(reason)}
	}
	q.checked(daemon.TransferPreflight{Available: true, TargetDaemon: protocol.TransferTargetDaemon{Host: "vassago"}, Sessions: []string{"a", "b"}, RunsThere: []daemon.RunsThere{unfit("a"), unfit("b")}}, nil)
	if !q.yes || q.profiles != nil || q.key(keyEnter) != cdChooseYes {
		t.Fatal("a move the target takes must be offered, with nothing to pick")
	}
	for _, size := range [][2]int{{120, 30}, {70, 16}} {
		box := q.View(size[0], size[1])
		text := strings.Join(strings.Fields(strings.ReplaceAll(ansi.Strip(strings.Join(box, " ")), "│", " ")), " ")
		if len(box) > size[1] || strings.Count(text, reason) != 1 || !strings.Contains(text, "/model after the move") {
			t.Fatalf("a %dx%d box must say once what the sessions wait for:\n%s", size[0], size[1], text)
		}
	}
}

func TestCDAMissingExtensionDoesNotAlwaysMeanUpdate(t *testing.T) {
	const words = "extension discord is built in here but failed to load, so it can't receive discord_bots"
	for code, want := range map[string][]string{
		daemon.TransferExtensionUnavailable: {"isn't available on vassago", "failed to load"},
		daemon.TransferUnsupported:          {"may be older", "failed to load there"},
	} {
		q := newCDQuestion("a", cdShotTarget, nil)
		q.checked(daemon.TransferPreflight{Reason: new(words), Code: new(code), TargetDaemon: protocol.TransferTargetDaemon{Host: "vassago"}}, nil)
		failed := newCDQuestion("a", cdShotTarget, nil)
		failed.move = daemon.Move{State: "failed", Error: &protocol.SafeReason{Code: code, Detail: words}}
		failed.phase = cdFailed
		for _, box := range []*Question{q, failed} {
			text := strings.ReplaceAll(ansi.Strip(strings.Join(box.View(120, 40), "\n")), "│", "")
			text = strings.Join(strings.Fields(text), " ")
			for _, w := range append(want, words) {
				if !strings.Contains(text, w) {
					t.Fatalf("%s: the box lacks %q:\n%s", code, w, text)
				}
			}
			if code == daemon.TransferExtensionUnavailable && strings.Contains(text, "Update albedo") {
				t.Fatalf("a quarantined extension must not ask to update albedo:\n%s", text)
			}
		}
	}
}

func TestCDChecklistIsOneChoiceAllOrLater(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	checklistShot(q, cdShotBindings())
	for _, key := range []tea.KeyPressMsg{{Code: tea.KeyExtended, Text: "y"}, {Code: tea.KeySpace}} {
		if q.key(key) != cdNothing {
			t.Fatalf("%q answered the checklist", key.String())
		}
	}
	if q.key(keyEnter) != cdFinish {
		t.Fatal("enter on the first line must finish")
	}
	if q.key(keyDown); q.key(keyEnter) != cdLater {
		t.Fatal("↓ then enter must be later")
	}
	if q.key(keyUp); q.key(keyEsc) != cdLater {
		t.Fatal("esc must be later")
	}
}

func TestCDChecklistFitsAShortScreen(t *testing.T) {
	q := newCDQuestion("a", cdShotTarget, nil)
	var bindings []daemon.MoveBinding
	for i := range 30 {
		bindings = append(bindings, daemon.MoveBinding{Kind: "schedule", ID: strconv.Itoa(i), Label: fmt.Sprintf("job %d", i), Detail: "every 1h · a prompt"})
	}
	checklistShot(q, bindings)
	box := q.View(80, 24)
	text := ansi.Strip(strings.Join(box, "\n"))
	if len(box) > 24 || !strings.Contains(text, "more") || !strings.Contains(text, "later") {
		t.Fatalf("%d rows:\n%s", len(box), text)
	}
}

func TestCDChecklistShowsTheTargetsNotesBeforeFinishing(t *testing.T) {
	notes := []string{"webhook alerts (w1): rotate", "webhook alerts (w2): rotate"}
	for _, bindings := range [][]daemon.MoveBinding{nil, cdShotBindings()[:1]} {
		q := newCDQuestion("a", cdShotTarget, nil)
		checklistShot(q, bindings)
		q.move.Lost = notes
		text := ansi.Strip(strings.Join(q.View(120, 40), "\n"))
		for _, note := range notes {
			if !strings.Contains(text, note) {
				t.Fatalf("%q is not on the checklist:\n%s", note, text)
			}
		}
	}
}

// A move pins a paired machine's address. The box keeps the name typed for
// it, and one reopened later keeps the name the daemon gives.
func TestCDNamesAPairedMachineThroughItsMove(t *testing.T) {
	id := strings.Repeat("a1", 32)
	preflight := daemon.TransferPreflight{Available: true, TargetDaemon: protocol.TransferTargetDaemon{Host: id}}
	typed := newCDQuestion("a", "desk:/w", nil)
	typed.checked(preflight, nil)
	typed.target = "iroh://" + id + "/w"
	reopened := newChecklistQuestion("a", &daemon.SessionMovePending{Host: "desk"})
	reopened.target = typed.target
	for _, q := range []*Question{typed, reopened} {
		if q.host() != "desk" || q.place() != "desk:/w" {
			t.Fatalf("shown as %q at %q", q.host(), q.place())
		}
	}
	unnamed := newCDQuestion("a", "iroh://"+id+"/w", nil)
	unnamed.checked(preflight, nil)
	if unnamed.host() != id[:12] {
		t.Fatalf("an unnamed machine shows as %q", unnamed.host())
	}
}
