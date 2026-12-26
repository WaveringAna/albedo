package transcript

import (
	"strings"

	"albedo/cli/internal/terminalclient/chrome"
)

// RenderLive owns the incremental renderer and resets it when the cached
// transcript or palette no longer describes the incoming entry.
func (r Renderer) RenderLive(before []Entry, entry Entry, flags DisplayFlags, sameEnd bool) (Renderer, []string) {
	if r.live == nil {
		r.live = &liveRender{}
	}
	live := r.live
	grows := entry.Kind == EntryAssistant || entry.Kind == EntryThinking
	switch {
	case !grows || !sameEnd || r.liveKind != entry.Kind ||
		live.ink != chrome.CurrentInk || !strings.HasPrefix(entry.Text, r.liveText):
		live.reset(r, before, entry, flags)
	case entry.Text != r.liveText:
		if !live.grow(r, entry, flags) {
			live.reset(r, before, entry, flags)
		}
	}
	r.liveKind, r.liveText = entry.Kind, entry.Text
	return r, live.shown
}

// liveRender is the entry streaming in as rows: the rows above its body, then
// the body's finished blocks, framed once, and the block still growing, framed
// again on each draw. shown is what the last draw left on screen.
//
// A finished piece ends at a position in the rendering rather than at a row's
// end: the padding that fills out a row arrives with the piece after it, so the
// line still growing is carried across Pieces, and framed with them.
type liveRender struct {
	// rows are the rows of the text so far, shown the same with the block
	// still growing framed on top; line is the row still arriving, and ink the
	// palette the rows were framed for.
	rows   []string
	shown  []string
	line   string
	ink    chrome.Ink
	blocks growingMarkdown
	// openRows and openLine are rows and line with the first settled pieces
	// of the open block framed on.
	openRows []string
	openLine string
	settled  int
}

// reset renders the entry whole, which is what a new reply and one whose
// rendering changed under it need.
func (l *liveRender) reset(r Renderer, before []Entry, entry Entry, flags DisplayFlags) {
	l.ink, l.blocks = chrome.CurrentInk, growingMarkdown{split: true}
	l.rows, l.line = r.LiveHead(before, entry, flags), ""
	l.openRows, l.settled = nil, 0
	l.shown = l.rows
	if !l.grow(r, entry, flags) {
		// text that cannot be split into blocks is rendered in one piece
		l.rows, _ = r.Block(before, entry, flags)
		l.shown, l.line = l.rows, ""
	}
}

// grow frames the lines the blocks that finished since the last draw completed,
// and frames the block still growing again on top of them. It reports false
// when the text has to be rendered whole.
func (l *liveRender) grow(r Renderer, entry Entry, flags DisplayFlags) bool {
	faint := entry.Kind == EntryThinking
	if faint && !flags.Thinking {
		// a thought hides its text until tools and thinking are shown
		return true
	}
	finished, open, ok := l.blocks.grow(r.linked(entry), r.TextWidth(), false)
	if !ok {
		return false
	}
	settled := l.blocks.open.settled
	if carried := l.blocks.carried; carried > 0 && carried == l.settled {
		// the open block finished, and its first pieces are framed already
		l.rows, l.line, finished = l.openRows, l.openLine, finished[carried:]
		l.openRows, l.settled = nil, 0
	}
	if len(finished) > 0 || len(settled) < l.settled {
		// the open block's pieces finished with it, or it is rendered whole now
		l.openRows, l.settled = nil, 0
	}
	l.rows, l.line = framePieces(r, entry, faint, l.rows, l.line, finished)
	if l.openRows == nil {
		l.openRows, l.openLine = l.rows, l.line
	}
	l.openRows, l.openLine = framePieces(r, entry, faint, l.openRows, l.openLine, settled[l.settled:])
	l.settled = len(settled)
	l.shown = r.LiveBody(l.openRows, entry, l.openLine+open, faint)
	return true
}

// framePieces adds the rows pieces complete to rows, and returns them with the
// line still arriving after them.
func framePieces(r Renderer, entry Entry, faint bool, rows []string, line string, pieces []string) ([]string, string) {
	for _, piece := range pieces {
		line += piece
		at := strings.LastIndexByte(line, '\n')
		if at < 0 {
			continue
		}
		rows = r.LiveBody(rows, entry, line[:at], faint)
		line = line[at+1:]
	}
	return rows, line
}

// pendingRows are your messages the daemon has not echoed yet, greyed out at
// the end of the transcript where they will settle. Each follows whatever is
// live above it, so the rails and names join up as they will once settled.
