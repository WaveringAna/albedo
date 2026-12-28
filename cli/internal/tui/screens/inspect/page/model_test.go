package page

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	"github.com/charmbracelet/x/ansi"
)

func TestPageDetailPreservesIndentAndFadesFencedCode(t *testing.T) {
	row := PageRow{
		ID:   "s/call-1",
		Text: "watch remote host · 26 min",
		Tone: ToneActive,
		Detail: new("running 26 min · cell\n\n" +
			"(・ω・)ﾉ waiting for output…\n\n" +
			"```python\nfor i in range(3):\n\tawait asyncio.sleep(20)\n```"),
	}
	lines := pageDetail(row, 48)
	plain := ansi.Strip(strings.Join(lines, "\n"))
	for _, want := range []string{"running 26 min · cell", "waiting for output", "for i in range(3):", "    await asyncio.sleep(20)"} {
		if !strings.Contains(plain, want) {
			t.Fatalf("pageDetail missing %q:\n%s", want, plain)
		}
	}
	if strings.Contains(plain, "```") {
		t.Fatalf("pageDetail left markdown fence markers in output:\n%s", plain)
	}
	if strings.Contains(plain, " · #s/call-1") && strings.HasPrefix(strings.Split(plain, "\n")[1], " · ") {
		t.Fatalf("pageDetail emitted leading separator before #id when Badge was empty:\n%s", plain)
	}
}

func TestPageViewRefreshesCalmlyAndIgnoresStaleTicks(t *testing.T) {
	m := New(nil, "s", "/jobs")
	m.SetSize(100, 24)
	initial := &PageDocument{
		Title:   "jobs",
		Summary: "1 background job running",
		Rows:    []PageRow{{ID: "j1", Text: "sleep 300 · <1 min", Tone: ToneActive, Detail: new("running <1 min · command")}},
	}
	m, _ = m.Update(pageLoadedMsg{Gen: m.Generation, Doc: initial})

	updated := &PageDocument{
		Title:   "jobs",
		Summary: "1 background job running",
		Rows:    []PageRow{{ID: "j1", Text: "sleep 300 · 1 min", Tone: ToneActive, Detail: new("running 1 min · command")}},
	}
	// Stale generation refresh is ignored.
	m, _ = m.Update(pageRefreshedMsg{Gen: m.Generation - 1, Doc: updated})
	if strings.Contains(ansi.Strip(m.View()), "running 1 min") {
		t.Fatalf("stale pageRefreshedMsg updated view:\n%s", ansi.Strip(m.View()))
	}

	// Current generation refresh updates doc without setting Busy.
	m, _ = m.Update(pageRefreshedMsg{Gen: m.Generation, Doc: updated})
	if !strings.Contains(ansi.Strip(m.View()), "running 1 min") {
		t.Fatalf("current pageRefreshedMsg did not update view:\n%s", ansi.Strip(m.View()))
	}
}

func TestPageDetailStripsTerminalControls(t *testing.T) {
	row := daemon.PageRow{ID: "\x1b[45mj1", Badge: new("\x1b[2Jactive"), Text: "\x1b]0;spoof\x07job title", Detail: new("\x1b[45mfirst\nsecond\x07\n\n```sh\n\x1b[2J\techo hi\n```")}
	raw := strings.Join(pageDetail(row, 60), "\n")
	for _, bad := range []string{"\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07"} {
		if strings.Contains(raw, bad) {
			t.Fatalf("page detail contains %q: %q", bad, raw)
		}
	}
	plain := ansi.Strip(raw)
	for _, want := range []string{"job title", "active · #j1", "first\nsecond", "    echo hi"} {
		if !strings.Contains(plain, want) {
			t.Fatalf("page detail missing %q: %s", want, plain)
		}
	}
}
