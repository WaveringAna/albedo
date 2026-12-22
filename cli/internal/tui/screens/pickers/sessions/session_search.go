package sessions

import (
	"context"
	"maps"
	"regexp"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// The daemon reads transcripts for searches of at least searchMinimum
// characters and refuses ones longer than searchMaximum.
const (
	searchMinimum  = 3
	searchMaximum  = 256
	searchDebounce = 250 * time.Millisecond
)

// SearchDueMsg ends the pause after typing that a transcript search waits out.
type SearchDueMsg struct{ request *searchRequest }

// SearchMsg carries one page of a transcript search back to the viewer.
type SearchMsg struct {
	Err     error
	request *searchRequest
	page    daemon.SessionMatches
}

// searchRequest names one pause or read by its address. A reply to any other
// than the current one is stale.
type searchRequest struct{ cancel context.CancelFunc }

// transcriptSearch is the daemon's half of the search. The rows it finds are
// the picker's Found, beside those the picker matches itself.
type transcriptSearch struct {
	err     error
	pattern *regexp.Regexp // the query's text in an excerpt, whatever its case
	request *searchRequest // the pause or read under way; nil when there is none
	query   daemon.SessionSearch
	next    string
	more    bool
}

func (s *transcriptSearch) stop() {
	if s.request != nil && s.request.cancel != nil {
		s.request.cancel()
	}
	*s = transcriptSearch{}
}

// searchQuery is what the daemon should search for now, zero for nothing.
func (m *Viewer) searchQuery() daemon.SessionSearch {
	text, _ := daemon.ParseSessionQuery(m.SearchInput.Value())
	if length := len([]rune(text)); m.Search == nil || length < searchMinimum || length > searchMaximum {
		return daemon.SessionSearch{}
	}
	if m.ArchiveView {
		return daemon.SessionSearch{Text: text, Filter: daemon.SessionFilter{Archived: new(true)}}
	}
	filter, _ := m.AppliedFilter()
	if filter.Archived == nil {
		// The list leaves archived sessions out unless asked for them.
		filter.Archived = new(false)
	}
	return daemon.SessionSearch{Text: text, Filter: filter}
}

// followSearch starts the transcript search again when the query has changed,
// after a pause in typing, and otherwise reads on once input reaches the last
// row.
func (m *Viewer) followSearch(msg tea.Msg) tea.Cmd {
	query := m.searchQuery()
	if query.Text == m.search.query.Text && query.Filter.Equal(m.search.query.Filter) {
		switch msg.(type) {
		case tea.KeyPressMsg, tea.MouseMsg:
			return m.moreMatches()
		}
		return nil
	}
	sameFilter := query.Filter.Equal(m.search.query.Filter)
	m.search.stop()
	var wait tea.Cmd
	found := map[string]string{}
	if query.Text != "" {
		request := &searchRequest{}
		m.search = transcriptSearch{query: query, pattern: regexp.MustCompile("(?i)" + regexp.QuoteMeta(query.Text)), request: request}
		wait = tea.Tick(searchDebounce, func(time.Time) tea.Msg { return SearchDueMsg{request: request} })
		for id, excerpt := range m.Found {
			// An excerpt that holds the new text still proves its session.
			if sameFilter && m.search.pattern.MatchString(excerpt) {
				found[id] = excerpt
			}
		}
	}
	if len(found) == len(m.Found) {
		return wait
	}
	return tea.Batch(wait, m.setFound(found))
}

// setFound replaces the rows the daemon found, and previews the row the
// highlight lands on when that moves it.
func (m *Viewer) setFound(found map[string]string) tea.Cmd {
	before, _ := m.Highlighted()
	m.Found = found
	m.ApplyFilter()
	m.rebuildGroups()
	return m.previewAfter(before.ID)
}

func (m *Viewer) handleSearchDue(msg SearchDueMsg) tea.Cmd {
	if msg.request == nil || msg.request != m.search.request {
		return nil
	}
	return m.readMatches()
}

// readMatches reads the search's next page. A changed query cancels it.
func (m *Viewer) readMatches() tea.Cmd {
	ctx, cancel := context.WithCancel(context.Background())
	request := &searchRequest{cancel: cancel}
	m.search.request = request
	search, query, next := m.Search, m.search.query, m.search.next
	return func() tea.Msg {
		defer cancel()
		page, err := search(ctx, query, next)
		return SearchMsg{Err: err, request: request, page: page}
	}
}

func (m *Viewer) handleSearchMsg(msg SearchMsg) tea.Cmd {
	if msg.request == nil || msg.request != m.search.request {
		return nil
	}
	m.search.request, m.search.err = nil, msg.Err
	if msg.Err != nil {
		return nil
	}
	found := map[string]string{}
	if m.search.next != "" {
		// The first page replaces rows kept from an earlier search.
		maps.Copy(found, m.Found)
	}
	m.search.more = msg.page.Next != "" && msg.page.Next != m.search.next
	m.search.next = msg.page.Next
	for id, excerpt := range msg.page.Excerpts {
		found[id] = strings.Join(strings.Fields(chrome.SingleLine(excerpt)), " ")
	}
	return tea.Batch(m.setFound(found), m.moreMatches())
}

// moreMatches reads the page after the last one shown, or the failed one
// again, while the highlight is on the last row.
func (m *Viewer) moreMatches() tea.Cmd {
	if m.search.request != nil || !m.search.more && m.search.err == nil || m.Cursor < len(m.Filtered)-1 {
		return nil
	}
	return m.readMatches()
}

// matchedText is the excerpt cut so its match shows within width columns, and
// the bytes of it that match.
func (m *Viewer) matchedText(excerpt string, width int) (string, []int) {
	at := m.search.pattern.FindStringIndex(excerpt)
	if at != nil && ansi.StringWidth(excerpt[:at[1]]) >= width {
		if cut := ansi.StringWidth(excerpt[:at[0]]) - width/4; cut > 0 {
			excerpt = ansi.TruncateLeft(excerpt, cut, "…")
			at = m.search.pattern.FindStringIndex(excerpt)
		}
	}
	var hits []int
	if at != nil {
		for i := at[0]; i < at[1]; i++ {
			hits = append(hits, i)
		}
	}
	return excerpt, hits
}
