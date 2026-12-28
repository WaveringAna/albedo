package agents

import (
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"
)

func TestAppendWrappedFieldSanitizesAndPreservesLineBreaks(t *testing.T) {
	rows := appendWrappedField(
		nil,
		"request",
		"\x1b]0;spoof\x07first\x1b[45m line\x07\nsecond line",
		60,
	)
	raw := strings.Join(rows, "\n")
	for _, bad := range []string{"\x1b]0;", "\x1b[45m", "\x07"} {
		if strings.Contains(raw, bad) {
			t.Fatalf("appendWrappedField leaked %q in %q", bad, raw)
		}
	}
	plain := ansi.Strip(raw)
	if !strings.Contains(plain, "first line \nsecond line") {
		t.Fatalf("appendWrappedField dropped line break or content:\n%q", plain)
	}
}

// The graph weighs what the daemon counted: bytes of a letter or of an
// agent's output, never a token estimate, and says so in its labels. Only a
// provider's own report is worded as tokens.
func TestAgentsGraphWeighsBytesAndLabelsThem(t *testing.T) {
	m := agentsShotModel(120, 30)
	m.apply(daemon.AgentEvent{Type: "mail", From: "lead", To: "coder", Kind: "message", Bytes: 3000})
	if len(m.packets) != 1 || m.packets[0].bytes != 3000 {
		t.Fatalf("a 3000-byte letter should travel as 3000, got %+v", m.packets)
	}
	m.apply(daemon.AgentEvent{Type: "activity", Session: "coder", Running: true, Activity: &daemon.Activity{OutputUTF8Bytes: 12_345, OutputScalars: 10_000, Lines: []struct {
		Kind string `json:"kind"`
		Text string `json:"text"`
	}{}}})
	if got := m.nodes["coder"].outputBytes; got != 12_345 {
		t.Fatalf("output bytes = %d, want the daemon's 12345", got)
	}
	m.nodes["coder"].usage = &daemon.Usage{PromptTokens: new(int64(48_200)), CompletionTokens: new(int64(1_200))}
	m.selected = "coder"
	view := ansi.Strip(m.View())
	for _, want := range []string{"12.3kB", "out", "last call 48.2k in · 1.2k out tok"} {
		if !strings.Contains(view, want) {
			t.Errorf("view lacks %q:\n%s", want, view)
		}
	}
	if strings.Contains(view, "▴12") && strings.Contains(view, "tok") && !strings.Contains(view, "last call") {
		t.Errorf("the graph still labels an estimate as tokens:\n%s", view)
	}
}

// The "you" node belongs to the drawing even though keyboard cycling skips it.
func TestClickPaintedGraphNode(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		m := agentsShotModel(rapid.IntRange(45, 140).Draw(t, "width"), rapid.IntRange(26, 48).Draw(t, "height"))
		for _, name := range []string{"you", "lead"} {
			found := false
			for y, line := range strings.Split(ansi.Strip(m.View()), "\n") {
				left, _, _ := strings.Cut(line, "│")
				pos := strings.Index(left, " "+name)
				if pos < 0 || !strings.ContainsAny(left[:pos], "◆●◉○") {
					continue
				}
				col := ansi.StringWidth(left[:pos]) + 1
				m, _ = m.Update(tea.MouseClickMsg{Button: tea.MouseLeft, X: col, Y: y})
				if m.selected != name {
					t.Fatalf("click on %s selected %s", name, m.selected)
				}
				found = true
				break
			}
			if !found {
				t.Fatalf("%s missing from graph", name)
			}
		}
	})
}
