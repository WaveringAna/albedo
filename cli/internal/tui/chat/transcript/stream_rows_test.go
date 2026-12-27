// A live draw renders the reply's open block and keeps the blocks that already
// finished, so the rows it shows have to be exactly what rendering the whole
// reply at once gives: the daemon e2e never sees a live view, and a reply that
// reflowed when it settled would only show up here.
package transcript

import (
	"slices"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
)

var liveSampleReply = strings.Join([]string{
	"### where the rows come from",
	"",
	"the transcript holds each entry's rows, and a reply still arriving holds only",
	"the block it is writing: `markdownPiece` renders that block against the one",
	"before it.",
	"",
	"- the finished blocks are framed once",
	"- the open block is rendered again on each draw",
	"- every row is wrapped to the body width and hung on the rail",
	"",
	"| piece | cost |",
	"| --- | --- |",
	"| finished block | once |",
	"| open block | per draw |",
	"",
	"```go",
	"func (g *growingMarkdown) grow(text string, width int) bool {",
	"",
	"\treturn g.scanned <= len(text)",
	"}",
	"```",
	"",
	"$$",
	`\sum_{i=0}^{n} i = \frac{n(n+1)}{2}`,
	"$$",
	"",
	"and a closing paragraph, with `inline code` in it.",
	"",
}, "\n")

// longBlock repeats lines until they reach size, so the block they make is
// long enough to be cut while it grows.
func longBlock(size int, lines ...string) string {
	var b strings.Builder
	for i := 0; b.Len() < size; i++ {
		b.WriteString(lines[i%len(lines)])
		b.WriteByte('\n')
	}
	return b.String()
}

// liveLongReplies are blocks long enough to be rendered in pieces as they
// grow, with what can reach from one of their lines into later ones.
var liveLongReplies = []struct{ name, body string }{
	{name: "long code", body: "intro\n\n```go\n" + longBlock(2400,
		"func main() {",
		"\tvalue := compute(1, \"the quick brown fox\") // a comment",
		"\tquery := `select *",
		"\t\tfrom rows",
		"\t\twhere id = 1",
		"\t\tand name = 'x'",
		"\t\tand kind = 'y'",
		"\t\torder by id`",
		"\t/* a comment",
		"\t   across",
		"\t   several",
		"\t   more",
		"\t   lines */",
		"\treturn",
		"}",
	) + "```\n\nafter the code"},
	{name: "long python", body: "```python\n" + longBlock(2400,
		"def f(x):",
		"    \"\"\"a docstring",
		"    across",
		"    several",
		"    more",
		"    lines",
		"    than",
		"    most\"\"\"",
		"    return x * 2  # double",
	) + "```\n"},
	{name: "long paragraph", body: "intro\n\n" + longBlock(2400,
		"the quick brown fox jumps over the lazy dog with `inline code` in it",
		"a line with **bold that reaches",
		"into the next line",
		"and the one after** and *emphasis* too",
		"then `a code span",
		"over lines` and",
		"and a [link that",
		"wraps](https://example.com) across lines, then 2 * 3 = 6",
	) + "\nafter the paragraph"},
	{name: "long code then more", body: "```go\n" + longBlock(2000, "\tvalue := compute(1, 2) // a line") +
		"```\n\nthe paragraph after the code block, which is long enough to arrive in parts\n" +
		"and has a second line\n\n- then a list\n- of two\n\n```sh\necho done\n```\nright after a fence\n\nthe end"},
	{name: "long code then a heading", body: "```go\n" + longBlock(1500, "\tvalue := compute(1, 2)") + "```\n\n# a heading\n\n> a quote"},
	{name: "long code then a table", body: "```go\n" + longBlock(1500, "\tvalue := compute(1, 2)") + "```\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n"},
	{name: "long paragraph then a list", body: longBlock(1500, "a line of a paragraph") + "\n1. one\n2. two\n\n> a quote\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n"},
	{name: "long paragraph then more", body: longBlock(2000, "a line of a long paragraph with *some* emphasis") +
		"\n```go\nfunc main() {}\n```\n\n# a heading\n\nand a last paragraph"},
	{name: "paragraph into heading", body: longBlock(1500, "a line of a paragraph that turns into a heading") + "---\n\nafter"},
	{name: "paragraph into table", body: longBlock(1500, "a line of a paragraph above a table") + "| a | b |\n| --- | --- |\n| 1 | 2 |\n"},
	{name: "paragraph into list", body: longBlock(1500, "a line of a paragraph above a list") + "- one\n- two\n"},
	{name: "unknown language", body: "```\n" + longBlock(1100, "plain lines with no language") + "```\n"},
}

// liveDeltas cuts text into the uneven pieces a provider streams.
func liveDeltas(text string, size int) []string {
	var deltas []string
	for at := 0; at < len(text); {
		end := min(len(text), at+size+at%(size*3))
		for end < len(text) && text[end]&0xc0 == 0x80 {
			end++
		}
		deltas = append(deltas, text[at:end])
		at = end
	}
	return deltas
}

// liveKind is an entry that grows as it streams: a reply, or a thought shown.
type liveKind struct {
	name  string
	event daemon.EventType
	entry EntryKind
	flags DisplayFlags
}

var (
	liveReply   = liveKind{name: "reply", event: daemon.EventText, entry: EntryAssistant}
	liveThought = liveKind{name: "thought", event: daemon.EventThinking, entry: EntryThinking, flags: DisplayFlags{Thinking: true}}
)

// streamLive streams deltas, checks each draw against a whole render,
// and returns the live renderer it ends with and the most pieces an open block
// was cut into.
func streamLive(t *testing.T, kind liveKind, deltas []string, width int) (*liveRender, int) {
	t.Helper()
	var state State
	history := state.Apply(daemon.StreamEvent{Type: daemon.EventUser, Text: "write it out", Source: "chat"}, "albedo")
	renderer, cuts := Renderer{bodyWidth: width}, 0
	for i, delta := range deltas {
		state.Apply(daemon.StreamEvent{Type: kind.event, Text: delta, MessageID: "live-1"}, "albedo")
		entry, _ := state.ActiveEntry("albedo")
		want, _ := renderer.Block(history, entry, kind.flags)
		var rows []string
		renderer, rows = renderer.RenderLive(history, entry, kind.flags, i > 0)
		cuts = max(cuts, len(renderer.live.blocks.open.settled))
		if !slices.Equal(rows, want) {
			t.Fatalf("delta %d (%q): live rows differ from a whole render\n got %q\nwant %q", i, delta, rows, want)
		}
	}
	return renderer.live, cuts
}

func TestLiveRowsMatchAWholeRender(t *testing.T) {
	for _, kind := range []liveKind{liveReply, liveThought} {
		for _, text := range []struct{ name, body string }{
			// a line reaching across blank lines keeps the reply whole, which
			// falls back to rendering it every draw
			{name: "raw html", body: "intro\n\n<pre>\nkeep\n\nthis\n</pre>\n\nafter"},
			{name: "sections", body: liveSampleReply},
		} {
			for _, width := range []int{36, 96} {
				t.Run(kind.name+"/"+text.name, func(t *testing.T) {
					body := text.body
					if kind.entry == EntryThinking {
						body = "considering\n\n" + body
					}
					live, _ := streamLive(t, kind, liveDeltas(body, 7), width)
					if live == nil || len(live.rows) == 0 {
						t.Fatalf("nothing was kept between draws: %+v", live)
					}
					// the blocks that finished were framed once, not again per draw
					if text.name == "sections" && live.blocks.blockStart == 0 {
						t.Fatal("no block finished, so every draw rendered the whole reply")
					}
				})
			}
		}
	}
}

// A long block is cut into pieces as it grows, and the pieces still have to
// show what rendering it whole does, up to its last byte.
func TestLiveRowsMatchAWholeRenderWhileCut(t *testing.T) {
	for _, text := range liveLongReplies {
		for _, width := range []int{36, 96} {
			t.Run(text.name, func(t *testing.T) {
				end := len(text.body) - 24
				deltas := append(liveDeltas(text.body[:end], 31), strings.Split(text.body[end:], "")...)
				kind := liveReply
				if text.name == "long code" && width == 36 {
					kind = liveThought
				}
				if _, cuts := streamLive(t, kind, deltas, width); strings.HasPrefix(text.name, "long") && cuts == 0 {
					t.Fatal("the long block was never cut, so every draw rendered all of it")
				}
			})
		}
	}
}

// A summarized note folds to one row and opens to its full text.
func TestJobNoteFoldsAndOpens(t *testing.T) {
	entry := Entry{Kind: EntryNote, Text: "job finished (exit_code=1, ran 4.2s): /usr/bin/cargo test --workspace --no-fail-fast", Timestamp: 7}
	renderer := Renderer{}
	folded := ansi.Strip(renderer.RenderEntry(entry, DisplayFlags{}, 100))
	if strings.Contains(folded, "\n") || !strings.Contains(folded, "cargo test --workspace --no-fail-fast · exit 1 · 4.2s") || strings.Contains(folded, "/usr/bin") {
		t.Fatalf("folded note: %q", folded)
	}
	if act, ok := ActionOf(renderer.RenderEntry(entry, DisplayFlags{}, 100)); !ok || act != (RowAction{VerbMore, EntryKey(entry)}) {
		t.Fatalf("folded note has no fold action: %v %v", act, ok)
	}
	renderer = renderer.Toggle(EntryKey(entry))
	if opened := ansi.Strip(renderer.RenderEntry(entry, DisplayFlags{}, 100)); !strings.Contains(opened, "exit_code=1") || !strings.Contains(opened, "/usr/bin/cargo") {
		t.Fatalf("opened note: %q", opened)
	}
}

// A letter from a child of this session folds to the sender's name and opens
// to its text; a letter from any other agent stays open.
func TestSubagentMailFoldsAndOpens(t *testing.T) {
	parent := "lead"
	renderer, _ := Renderer{}.ShowStarted([]daemon.StartedSession{
		{ID: "child", ParentID: &parent},
		{ID: "peer"},
	})
	for _, tt := range []struct {
		name   string
		entry  Entry
		folded bool
	}{
		{"a child's message", Entry{MailKind: "message", SenderSessionID: "child"}, true},
		{"an answer whose sender is gone", Entry{MailKind: "result", MailAnswer: true}, true},
		{"a peer's message", Entry{MailKind: "message", SenderSessionID: "peer"}, false},
		{"a stranger's message", Entry{MailKind: "message", SenderSessionID: "other"}, false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			entry := tt.entry
			entry.Kind, entry.Source, entry.Speaker, entry.Text = EntryUser, daemon.SourceMail, "Scout", "four findings"
			shown := renderer.RenderEntry(entry, DisplayFlags{}, 100)
			if !tt.folded {
				if _, ok := ActionOf(shown); ok || !strings.Contains(ansi.Strip(shown), "four findings") {
					t.Fatalf("letter is not open: %q", ansi.Strip(shown))
				}
				return
			}
			if got := ansi.Strip(shown); got != "▸ received mail from scout" {
				t.Fatalf("folded letter: %q", got)
			}
			if act, ok := ActionOf(shown); !ok || act != (RowAction{VerbMore, EntryKey(entry)}) {
				t.Fatalf("folded letter has no fold action: %v %v", act, ok)
			}
			opened := ansi.Strip(renderer.Toggle(EntryKey(entry)).RenderEntry(entry, DisplayFlags{}, 100))
			if !strings.HasPrefix(opened, "▾ received mail from scout\n") || !strings.Contains(opened, "four findings") {
				t.Fatalf("opened letter: %q", opened)
			}
		})
	}
}
