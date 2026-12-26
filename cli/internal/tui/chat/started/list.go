// Package started is the list of sessions a session started: which there are,
// which one the keyboard is on, and what the row of each says.
package started

import (
	"regexp"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

// List is the sessions a session started, drawn as a row each
// between the messages they were started between. The daemon's record of who
// started whom is the only source, so one an agent spawned in a turn and one a
// click made without a turn read the same.
type List struct {
	// sessions are ordered by when they were created.
	sessions []daemon.StartedSession
	// selected is the ID of the row the keyboard is on, or "".
	selected string
	// frame counts animation ticks for the rows of working sessions.
	frame int
}

// New orders sessions by when they were created.
func New(sessions []daemon.StartedSession) List {
	ordered := slices.Clone(sessions)
	slices.SortStableFunc(ordered, func(a, b daemon.StartedSession) int {
		if a.CreatedAtMs() != b.CreatedAtMs() {
			return int(max(-1, min(1, a.CreatedAtMs()-b.CreatedAtMs())))
		}
		return strings.Compare(a.ID, b.ID)
	})
	return List{sessions: ordered, selected: "", frame: 0}
}

// Update is the list with sessions in place of the ones it held, keeping the
// row the keyboard is on when it is still there.
func (s List) Update(sessions []daemon.StartedSession) List {
	next := New(sessions)
	next.frame = s.frame
	return next.Select(s.selected)
}

// Empty reports whether nothing was started.
func (s List) Empty() bool { return len(s.sessions) == 0 }

// Find is the started session with id.
func (s List) Find(id string) (daemon.StartedSession, bool) {
	at := s.index(id)
	if at < 0 {
		return daemon.StartedSession{}, false
	}
	return s.sessions[at], true
}

func (s List) index(id string) int {
	return slices.IndexFunc(s.sessions, func(session daemon.StartedSession) bool { return session.ID == id })
}

// Working reports whether any started session has a turn in hand.
func (s List) Working() bool {
	return slices.ContainsFunc(s.sessions, daemon.StartedSession.Working)
}

// SamePlaces reports whether other puts the same rows in the same places and
// has the same sessions closed out, so that only what the rows say can differ:
// closing one out also crosses it off in the messages that link to it.
func (s List) SamePlaces(other List) bool {
	return slices.EqualFunc(s.sessions, other.sessions, func(a, b daemon.StartedSession) bool {
		return a.ID == b.ID && a.CreatedAtMs() == b.CreatedAtMs() && a.ClosedOut() == b.ClosedOut()
	})
}

// Selected is the ID of the row the keyboard is on, or "".
func (s List) Selected() string { return s.selected }

// Select puts the keyboard on the row of id, or on none for "".
func (s List) Select(id string) List {
	s.selected = ""
	if s.index(id) >= 0 {
		s.selected = id
	}
	return s
}

// Tick moves the working rows' animation on by one frame.
func (s List) Tick() List {
	s.frame++
	return s
}

// Between is the sessions created at or after from and before until.
func (s List) Between(from, until int64) []daemon.StartedSession {
	first := slices.IndexFunc(s.sessions, func(session daemon.StartedSession) bool { return session.CreatedAtMs() >= from })
	if first < 0 {
		return nil
	}
	found := s.sessions[first:]
	if end := slices.IndexFunc(found, func(session daemon.StartedSession) bool { return session.CreatedAtMs() >= until }); end >= 0 {
		found = found[:end]
	}
	return found
}

// workingFrames mark a working session's row, all one width.
var workingFrames = [...]string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}

// Row is one session: its name, the model it runs, and how it is
// getting on. The name gives way last.
func (s List) Row(session daemon.StartedSession, width int) string {
	selected := s.selected == session.ID
	style := func(plain string, render func(...string) string) string {
		if selected {
			return plain
		}
		return render(plain)
	}
	name, model := chrome.SessionTitle(session.Title), chrome.ShortModelID(chrome.SingleLine(session.Model))
	mark := ""
	if session.Working() {
		mark = " " + workingFrames[s.frame%len(workingFrames)]
	}
	state, doing := stateOf(session)
	stateStyle := chrome.DefaultStyles.Faint
	if session.Status.BlockingReason != "" {
		stateStyle = chrome.DefaultStyles.Warning
	}
	lead := "↳ "
	if session.ClosedOut() {
		lead = "✓ "
	}
	room := max(1, width-ansi.StringWidth(lead)-ansi.StringWidth(mark))
	facts := ""
	if model != "" {
		facts = " · " + model
	}
	facts += " · " + state
	name = ansi.Truncate(name, max(min(room, 12), room-ansi.StringWidth(facts)), "…")
	facts = ansi.Truncate(facts, max(0, room-ansi.StringWidth(name)), "…")
	if left := room - ansi.StringWidth(name) - ansi.StringWidth(facts); doing != "" && left >= 12 {
		facts += ansi.Truncate(" · "+doing, left, "…")
	}
	nameStyle := chrome.DefaultStyles.Bold
	if session.ClosedOut() {
		nameStyle = chrome.DefaultStyles.Muted.Strikethrough(true)
	}
	row := style(lead, chrome.DefaultStyles.Busy.Render) + style(name, nameStyle.Render) +
		style(mark, chrome.DefaultStyles.Agent.Render) + style(facts, stateStyle.Render)
	if selected {
		row = chrome.DefaultStyles.Selected.Render(row)
	}
	return row
}

// stateOf is how a session is getting on in a word, then what it is
// doing or what stands in its way.
func stateOf(session daemon.StartedSession) (state, detail string) {
	switch {
	case session.Status.BlockingReason != "":
		return "blocked", chrome.SingleLine(session.Status.BlockingReason)
	case session.Working():
		return "working", chrome.SingleLine(session.Doing)
	case session.Closed:
		return "closed", ""
	case session.ClosedOut():
		return "archived", ""
	}
	return "idle", ""
}

var (
	// sessionLink is a link to a session as a message writes it.
	sessionLink = regexp.MustCompile(`\[([^\[\]\n]+)\]\(session:([\w-]+)\)`)
	listItem    = regexp.MustCompile(`^(\s*(?:[-*+]|\d{1,9}[.)])\s+)(\S.*)$`)
	fenceLine   = regexp.MustCompile("^\\s*(?:```|~~~)")
)

// Names writes each session link in text as the session's name alone, for a
// view that shows a message without its Markdown.
func Names(text string) string { return sessionLink.ReplaceAllString(text, "$1") }

// Link writes the session links of a message's Markdown as the terminal shows
// them: the session's name, ticked once it is closed out. A list item is
// crossed off once every session it links to is.
func (s List) Link(text string) string {
	if !strings.Contains(text, "](session:") {
		return text
	}
	lines := strings.Split(text, "\n")
	fenced := false
	for i, line := range lines {
		if fenceLine.MatchString(line) {
			fenced = !fenced
		}
		links := sessionLink.FindAllStringSubmatch(line, -1)
		if fenced || len(links) == 0 {
			continue
		}
		done := func(link []string) bool {
			session, ok := s.Find(link[2])
			return ok && session.ClosedOut()
		}
		item := listItem.FindStringSubmatch(line)
		if item != nil && !slices.ContainsFunc(links, func(link []string) bool { return !done(link) }) {
			lines[i] = item[1] + "✓ ~~" + sessionLink.ReplaceAllString(item[2], "$1") + "~~"
			continue
		}
		lines[i] = sessionLink.ReplaceAllStringFunc(line, func(found string) string {
			link := sessionLink.FindStringSubmatch(found)
			if done(link) {
				return "✓ ~~" + link[1] + "~~"
			}
			return "**" + link[1] + "**"
		})
	}
	return strings.Join(lines, "\n")
}
