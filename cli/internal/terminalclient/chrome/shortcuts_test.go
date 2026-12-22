package chrome

import (
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"

	"albedo/cli/internal/testutil/property"
)

// At every width the key under the pointer must be the one actually printed,
// even after aliases wrap and a short dialog scrolls past earlier actions.
func TestShortcutAtPaintedBinding(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(20, 110).Draw(t, "width")
		height := rapid.IntRange(11, 32).Draw(t, "height")
		cursor := rapid.IntRange(0, 4).Draw(t, "action")
		menu := NewShortcutMenu(ShortcutHints([]Hint{
			{Key: "enter", Does: "apply"},
			{Key: VerticalKeys, Does: "select"},
			{Key: TabKeys, Does: "select", AliasFor: VerticalKeys},
			{Key: NextPreviousKeys, Does: "select", AliasFor: VerticalKeys},
			{Key: "ctrl+o", Label: "open", Does: "select"},
			{Key: "esc", Does: "close"},
		}), cursor, rapid.IntRange(0, 10).Draw(t, "offset"), width, height)
		want := []string{"enter", VerticalKeys, "ctrl+o", "F1", "esc"}[cursor]
		if got := menu.PrimaryKey(); got != want {
			t.Fatalf("action %d dispatched %q, want %q", cursor, got, want)
		}
		frame := strings.Split(ansi.Strip(menu.Render("", width, height)), "\n")
		found := false
		for y, row := range frame {
			for key, binding := range map[string]string{
				"enter": "enter", "↑↓": VerticalKeys, "tab/shift+tab": TabKeys,
				"ctrl+n/p": NextPreviousKeys, "open": "ctrl+o", "F1": "F1", "esc": "esc",
			} {
				before, _, ok := strings.Cut(row, key)
				if !ok || strings.Contains(row, "enter run") {
					continue
				}
				col := ansi.StringWidth(key) - 1
				got, at, dismiss := menu.Hit(ansi.StringWidth(before)+col, y)
				if got != binding || at != col || dismiss {
					t.Fatalf("click on %q in %q returned %q at %d", key, row, got, at)
				}
				found = found || binding == want
			}
		}
		if !found {
			t.Fatalf("selected binding %q missing from %q", want, frame)
		}
	})
}

// A clipped binding, a separator, and status text must never trigger a key.
func TestFooterTargetsOnlyCompleteBindings(t *testing.T) {
	hints := []Hint{
		{Key: "enter", Label: "↵", Does: "open"},
		{Key: VerticalKeys, Does: "select"},
		{Key: "ctrl+r", Does: "refresh"},
		{Key: "esc", Does: "back"},
	}
	property.Check(t, func(t *rapid.T) {
		width := rapid.IntRange(3, 90).Draw(t, "width")
		urgent := rapid.Bool().Draw(t, "urgent")
		text, spans := LayoutFooter(width, hints, "12 sessions", urgent)
		lines := strings.Split(ansi.Strip(text), "\n")
		row := lines[len(lines)-1]
		for _, h := range ShortcutHints(hints) {
			label := ansi.Strip(KeyHints(h))
			before, _, painted := strings.Cut(row, label)
			start := ansi.StringWidth(before)
			var matched bool
			for _, span := range spans {
				if span.Key == h.Key {
					if !painted || span.Start != start || span.End != start+ansi.StringWidth(label) {
						t.Fatalf("%q has misplaced target %+v in %q", label, span, row)
					}
					matched = true
				}
			}
			if painted != matched {
				t.Fatalf("binding %q painted=%t clickable=%t in %q", h.Key, painted, matched, row)
			}
		}
	})
}

func TestShortModelIDDropsOnlyTheNamespacePath(t *testing.T) {
	for id, want := range map[string]string{
		"claude-opus-5":                          "claude-opus-5",
		"accounts/fireworks/routers/ultrafast-1": "ultrafast-1",
		"accounts/fireworks/models/":             "accounts/fireworks/models/",
	} {
		if got := ShortModelID(id); got != want {
			t.Errorf("ShortModelID(%q) = %q, want %q", id, got, want)
		}
	}
}

func TestLinkAtFindsTheHyperlinkPaintedOverACell(t *testing.T) {
	const url = "https://login.example/authorize?scope=a;b&state=7f3c9a1e"
	rows := LinkRows(url, 20)
	if len(rows) < 2 {
		t.Fatalf("the URL fits one row: %q", rows)
	}
	// The renderer measures a joined emoji by the terminal's own rule, so the
	// cells after one differ between the two.
	for _, widths := range []ansi.Method{ansi.WcWidth, ansi.GraphemeWidth} {
		label := "日本 👩‍💻 "
		first := widths.StringWidth(label)
		last := first + len(ansi.Strip(rows[0])) - 1
		frame := "\x1b[1mtitle\x1b[m\n" + label + rows[0] + " after\n" + label + rows[1]
		for _, at := range []struct {
			x, y int
			want string
		}{
			{first, 1, url},
			{last, 1, url},
			{first, 2, url},
			{first - 1, 1, ""},
			{last + 1, 1, ""},
			{0, 0, ""},
			{500, 1, ""},
			{0, 9, ""},
			{-1, 1, ""},
		} {
			if got := LinkAt(frame, at.x, at.y, widths); got != at.want {
				t.Errorf("%v: LinkAt(%d, %d) = %q, want %q", widths, at.x, at.y, got, at.want)
			}
		}
	}
}
