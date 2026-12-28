package chrome

import (
	"strings"
	"unicode"

	"albedo/cli/internal/terminalui/presentation"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
)

func FirstLine(text string) string {
	for line := range strings.SplitSeq(text, "\n") {
		if line = strings.TrimSpace(line); line != "" {
			return line
		}
	}
	return ""
}

// SingleLine strips ANSI escapes, control characters, and direction overrides
// so dynamic text stays safely on one display row.
func SingleLine(text string) string {
	return presentation.SessionText(ansi.Strip(text))
}

// PlainLines returns text as rows of printable cells: untrusted text may carry
// ANSI escapes, tabs, direction overrides, and control characters that would
// corrupt surrounding UI.
func PlainLines(text string) []string {
	text = strings.NewReplacer("\r\n", "\n", "\r", "\n", "\t", "    ").Replace(ansi.Strip(text))
	return strings.Split(strings.Map(func(r rune) rune {
		if (unicode.IsControl(r) && r != '\n') || (r >= '\u202a' && r <= '\u202e') || (r >= '\u2066' && r <= '\u2069') {
			return ' '
		}
		return r
	}, text), "\n")
}

// PlainText sanitizes multiline text while preserving intentional line breaks.
func PlainText(text string) string { return strings.Join(PlainLines(text), "\n") }

// ShortModelID is for display only. Requests and search use the full id.
func ShortModelID(id string) string {
	_, short, ok := strings.CutLast(id, "/")
	if !ok || short == "" {
		return id
	}
	return short
}

const UntitledSession = "Untitled session"

// SessionTitle returns the displayed title for a session.
func SessionTitle(title string) string {
	title = strings.TrimSpace(SingleLine(title))
	if title == "" || title == "new session" {
		return UntitledSession
	}
	return title
}

// JoinOr uses fallback for an empty list.
func JoinOr(items []string, sep, empty string) string {
	if len(items) == 0 {
		return empty
	}
	return strings.Join(items, sep)
}

// LinkRows is a URL broken into rows of at most width cells, one list entry
// per row: the frame clips an entry to a single row, so a newline inside one
// would cut the link off after its first line. A terminal finds a URL only
// within one row, so each row also carries the whole URL as an OSC 8
// hyperlink (the same id on every row joins them), which stays clickable
// across the breaks.
func LinkRows(url string, width int) []string {
	rows := strings.Split(ansi.Hardwrap(url, max(1, width), true), "\n")
	id := "id=albedo-link"
	out := make([]string, len(rows))
	for i, row := range rows {
		out[i] = ansi.SetHyperlink(url, id) + DefaultStyles.Faint.Underline(true).Render(row) + ansi.ResetHyperlink()
	}
	return out
}

// LinkAt is the URL of the OSC 8 hyperlink painted over cell x, y of a frame,
// or "" where there is none. widths is how the terminal measures text, as the
// renderer that painted the frame did.
func LinkAt(frame string, x, y int, widths ansi.Method) string {
	rows := strings.Split(frame, "\n")
	if x < 0 || y < 0 || y >= len(rows) {
		return ""
	}
	for _, line := range uv.NewStyledString(rows[y]).Lines(widths) {
		for _, cell := range line {
			if x < cell.Width {
				if cell.Link == nil {
					return ""
				}
				return cell.Link.URL
			}
			x -= cell.Width
		}
	}
	return ""
}

// OnOff labels a toggle’s current or next state.
func OnOff(on bool) string {
	if on {
		return "on"
	}
	return "off"
}

// Text is an optional wire string, empty when the daemon sent none.
func Text(value *string) string {
	if value == nil {
		return ""
	}
	return *value
}
