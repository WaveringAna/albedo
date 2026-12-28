package transfer

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	"github.com/charmbracelet/x/ansi"
)

func assertNoEscapes(t *testing.T, name, raw string, forbidden ...string) {
	t.Helper()
	for _, bad := range forbidden {
		if strings.Contains(raw, bad) {
			t.Fatalf("%s leaked %q in %q", name, bad, raw)
		}
	}
}

func TestCDQuestionAndChecklistSanitizeDynamicText(t *testing.T) {
	t.Run("cdQuestion unavailable and picks", func(t *testing.T) {
		q := newCDQuestion("a", "\x1b]0;evil\x07peer\x1b[45m:/repo", nil)
		q.checked(daemon.TransferPreflight{
			Available: false,
			Code:      new(daemon.TransferTargetOlder),
			Reason:    new("\x1b[2Jbad\x07\nreason"),
		}, nil)
		raw := strings.Join(q.View(80, 30), "\n")
		assertNoEscapes(t, "cdQuestion unavailable", raw, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		plain := ansi.Strip(raw)
		for _, want := range []string{"peer:/repo", "bad", "reason"} {
			if !strings.Contains(plain, want) {
				t.Fatalf("cdQuestion unavailable missing %q:\n%s", want, plain)
			}
		}

		qp := newCDQuestion("a", "vassago:/repo", nil)
		qp.checked(daemon.TransferPreflight{
			Available: true,
			RunsThere: []daemon.RunsThere{{
				SessionID:    "a",
				Name:         "\x1b[45mmain\x07",
				Model:        "\x1b[2Jclaude",
				Reason:       new("\x1b]0;x\x07missing\nkey"),
				Alternatives: []string{"\x1b[45mbedrock\x07"},
			}},
		}, nil)
		rawPicks := strings.Join(qp.View(80, 30), "\n")
		assertNoEscapes(t, "cdQuestion picks", rawPicks, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		plainPicks := ansi.Strip(rawPicks)
		for _, want := range []string{"main  · claude", "missing", "key; run it there on", "bedrock"} {
			if !strings.Contains(plainPicks, want) {
				t.Fatalf("cdQuestion picks missing %q:\n%s", want, plainPicks)
			}
		}
	})

	t.Run("cdChecklist notes and bindings", func(t *testing.T) {
		q := newCDQuestion("a", "\x1b[45mvassago:/repo", nil)
		checklistShot(q, []daemon.MoveBinding{{
			Kind:   "\x1b[45mhook\x07",
			ID:     "h1",
			Label:  "\x1b]0;spoof\x07alerts\nline2",
			Detail: "\x1b[2Jdetail\x07",
			OldURL: new("https://old/\x1b[45ma"),
			NewURL: new("https://new/\x1b[45mb"),
			Status: "failed",
			Error:  new("\x1b[45mdisarm\nfailed\x07"),
		}})
		q.move.Lost = []string{"\x1b[45mrotate\nsecret\x07"}
		q.failure = "\x1b[2Jretry\nlater\x07"

		raw := strings.Join(q.View(90, 40), "\n")
		assertNoEscapes(t, "cdChecklist", raw, "\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07")
		plain := ansi.Strip(raw)
		for _, want := range []string{"vassago:/repo", "alerts", "line2", "rotate", "secret", "disarm", "failed", "retry", "later"} {
			if !strings.Contains(plain, want) {
				t.Fatalf("cdChecklist missing %q:\n%s", want, plain)
			}
		}
	})
}
