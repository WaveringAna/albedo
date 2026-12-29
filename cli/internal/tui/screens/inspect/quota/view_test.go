package quota

import (
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"

	"github.com/charmbracelet/x/ansi"
)

func TestTextTrailLabelsTheReadingsItLists(t *testing.T) {
	m := New(nil)
	m.at = quotaNow
	r := daemon.QuotaObservation{Provider: "github-copilot", AccountID: "fixture", LimitID: "premium_interactions"}
	var counts []quotaCount
	for n := 13; n > 0; n-- {
		counts = append(counts, quotaCount{At: quotaNow.Add(-time.Duration(n) * time.Hour), Text: "3 credits used"})
	}
	counts[0].Text = "1 credit used"
	m.trails[quotaKey(r)] = quotaTrail{counts: counts}
	lines := m.textTrail(r, 50)
	if len(lines) != 13 || ansi.Strip(lines[0]) != "last 12 readings" {
		t.Fatalf("want a heading and 12 readings, got %q", lines)
	}
	if strings.Contains(strings.Join(lines, "\n"), counts[0].Text) {
		t.Fatal("the oldest reading should not be listed")
	}
}

func TestLongTextTagKeepsTheResetVisible(t *testing.T) {
	text := strings.Repeat("x", 120)
	resets := quotaNow.Add(63 * time.Hour).Format(time.RFC3339)
	r := daemon.QuotaObservation{
		UsedText: &text, ObservedAt: quotaNow.Format(time.RFC3339), ResetsAt: &resets,
	}
	tag := ansi.Strip(quotaTag(r, quotaNow))
	if strings.Contains(tag, text) || !strings.Contains(tag, "…") || !strings.HasSuffix(tag, "in 2d15h") {
		t.Fatalf("want a shortened count and its reset in the tag, got %q", tag)
	}
}
