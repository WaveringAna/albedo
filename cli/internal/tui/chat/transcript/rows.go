package transcript

import (
	"regexp"
	"strings"

	"github.com/charmbracelet/x/ansi"
)

func PlaceWithin(rows []string, offset, oldRows int, want string, hasWant bool) int {
	if len(rows) == 0 {
		return 0
	}
	if len(rows) == oldRows {
		return max(0, min(offset, len(rows)-1))
	}
	if hasWant && offset >= 0 && offset < len(rows) && rows[offset] == want {
		return offset
	}
	if fromEnd := len(rows) - (oldRows - offset); hasWant && fromEnd >= 0 && fromEnd < len(rows) && rows[fromEnd] == want {
		return fromEnd
	}
	scaled := max(0, min(len(rows)-1, offset*len(rows)/max(1, oldRows)))
	if hasWant {
		if best, found := nearestMatchingRow(rows, want, scaled); found {
			return best
		}
	}
	return scaled
}

func nearestMatchingRow(rows []string, want string, scaled int) (int, bool) {
	best, bestDist := -1, len(rows)+1
	for i, row := range rows {
		if row != want {
			continue
		}
		dist := i - scaled
		if dist < 0 {
			dist = -dist
		}
		if dist < bestDist {
			best, bestDist = i, dist
		}
	}
	return best, best >= 0
}

func AnchorPreviewOffset(oldRows []string, oldSpans []PreviewSpan, oldTop int, newRows []string, newSpans []PreviewSpan, height int) (int, bool) {
	for _, old := range oldSpans {
		if oldTop < old.start || oldTop >= old.end {
			continue
		}
		for _, span := range newSpans {
			if span.id != old.id || span.seq != old.seq || span.kind != old.kind {
				continue
			}
			row := PlaceWithin(newRows[span.start:span.end], oldTop-old.start, old.end-old.start, oldRows[oldTop], true)
			return len(newRows) - height - (span.start + row), true
		}
		break
	}
	return 0, false
}

type PreviewSpan struct {
	id         string
	kind       EntryKind
	seq        int64
	start, end int
}

func PreviewRows(entries []Entry, renderer Renderer, flags DisplayFlags) []string {
	rows, _ := renderPreview(entries, renderer, flags, false)
	return rows
}

func RenderPreview(entries []Entry, workspace string, width int, flags DisplayFlags) ([]string, []PreviewSpan) {
	return renderPreview(entries, Renderer{bodyWidth: width, workspace: workspace}, flags, true)
}

func renderPreview(entries []Entry, renderer Renderer, flags DisplayFlags, track bool) ([]string, []PreviewSpan) {
	var rows []string
	var spans []PreviewSpan
	appendBlock := func(entry Entry, block []string) {
		if track && len(block) > 0 {
			spans = append(spans, PreviewSpan{entry.ID, entry.Kind, entry.Seq, len(rows), len(rows) + len(block)})
		}
		rows = append(rows, block...)
	}
	for i, entry := range entries {
		block, _ := renderer.Settle(entries[:i], false, entry, flags)
		// Inter-turn signoffs are synthetic; the following user entry
		// supplies their durable boundary. The final signoff stays at zero.
		if entry.Kind == EntryTurnEnd && entry.Seq == 0 && i+1 < len(entries) {
			entry.Seq = entries[i+1].Seq
			entry.ID = entries[i+1].ID
		}
		appendBlock(entry, block)
	}
	if len(entries) > 0 {
		appendBlock(entries[len(entries)-1], renderer.OpenBurst(entries, flags))
	}
	return rows, spans
}

// svWrap word-wraps plain text into at most maxLines lines of width columns.

func WrapOrChunkLine(line string, width int) []string {
	if width <= 0 {
		width = 80
	}
	if ansi.StringWidth(line) <= width {
		return []string{line}
	}
	rows := wrapLineWords(line, width)
	return reopenRowStyles(rows)
}

func wrapLineWords(line string, width int) []string {
	// Match wrap-ansi's hard:true, trim:false word placement: a separator
	// consumes a cell before deciding whether the next word fits.
	words := strings.Split(line, " ")
	rows := []string{""}
	used := 0
	for i, word := range words {
		if i > 0 {
			rows, used = appendSeparatorSpace(rows, used, width)
		}
		rows, used = appendWrappedWord(rows, word, used, width)
	}
	return rows
}

func appendSeparatorSpace(rows []string, used, width int) ([]string, int) {
	if used >= width {
		rows = append(rows, "")
		used = 0
	}
	rows[len(rows)-1] += " "
	return rows, used + 1
}

func appendWrappedWord(rows []string, word string, used, width int) ([]string, int) {
	wordWidth := ansi.StringWidth(word)
	if wordWidth > width {
		remaining := width - used
		breaksHere := 1 + (wordWidth-remaining-1)/width
		breaksNext := (wordWidth - 1) / width
		if breaksNext < breaksHere {
			rows = append(rows, "")
		}
		wrapped := strings.Split(ansi.Hardwrap(rows[len(rows)-1]+word, width, true), "\n")
		rows[len(rows)-1] = wrapped[0]
		rows = append(rows, wrapped[1:]...)
		return rows, ansi.StringWidth(rows[len(rows)-1])
	}
	if used+wordWidth > width && used > 0 && wordWidth > 0 {
		rows = append(rows, "")
		used = 0
	}
	rows[len(rows)-1] += word
	return rows, used + wordWidth
}

// reopenRowStyles ensures every viewport row can be rendered alone after a
// history scroll by reopening styles that cross a physical wrap, as wrap-ansi
// does for the TS rows.
func reopenRowStyles(rows []string) []string {
	style := ""
	for i, row := range rows {
		if style != "" {
			rows[i] = style + row
		}
		style = advanceRowStyle(style, row)
		if style != "" && i < len(rows)-1 {
			rows[i] += "\x1b[0m"
		}
	}
	return rows
}

func advanceRowStyle(style, row string) string {
	for _, code := range sgrCode.FindAllString(row, -1) {
		if code == "\x1b[0m" || code == "\x1b[m" {
			style = ""
		} else {
			style += code
		}
	}
	return style
}

var sgrCode = regexp.MustCompile(`\x1b\[[0-9;]*m`)

// SettledKey names what an entry's settled rows depend on: the entry, the
// author and time before it, how it joins the entry above, and the burst it
// ends, by the IDs at its ends and how it joins the entry above that.
type SettledKey struct {
	geometry       Geometry
	id             string
	burstFirst     string
	burstLast      string
	prior          prior
	flags          DisplayFlags
	burst          int
	epoch          int
	follows        Lane
	burstFollows   Lane
	separated      bool
	burstSeparated bool
}

// SettledKey is false for an entry, or a burst end, without an ID to name.
func (r Renderer) SettledKey(before []Entry, entry Entry, flags DisplayFlags, epoch int) (SettledKey, bool) {
	key := SettledKey{
		geometry:       r.Geometry(),
		id:             entry.ID,
		burstFirst:     "",
		burstLast:      "",
		prior:          priorOf(before),
		flags:          flags,
		burst:          0,
		epoch:          epoch,
		follows:        0,
		burstFollows:   0,
		separated:      false,
		burstSeparated: false,
	}
	if entry.ID == "" || Compact(entry, flags) {
		return key, false
	}
	if n := len(before); n > 0 {
		key.follows, key.separated = LaneOf(before[n-1]), Separated(&before[n-1], entry, flags)
	}
	burst := TrailingBurst(before, flags)
	if len(burst) == 0 {
		return key, true
	}
	key.burstFirst, key.burstLast, key.burst = burst[0].ID, burst[len(burst)-1].ID, len(burst)
	if n := len(before) - len(burst); n > 0 {
		key.burstFollows, key.burstSeparated = LaneOf(before[n-1]), Separated(&before[n-1], burst[0], flags)
	}
	return key, key.burstFirst != "" && key.burstLast != ""
}
