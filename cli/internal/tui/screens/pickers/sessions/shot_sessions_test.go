// The session list in every state a person sees, for the shot gallery. A
// plain test run draws each state and writes nothing.
package sessions

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"albedo/cli/internal/tui/chat/transcript"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

func init() {
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	ctrl := func(r rune) tea.Msg { return tea.KeyPressMsg{Code: r, Mod: tea.ModCtrl} }
	tuishots.Register("sessions",
		tuishots.State{Name: "list", View: sessionsShot(nil)},
		tuishots.State{Name: "filtering", View: sessionsShot(nil, tuishots.TypedKeys("warm")...)},
		tuishots.State{Name: "unicode-filtering", View: sessionsShot(func(m *Viewer) {
			m.SetSessions([]daemon.Session{{ID: "unicode", Title: "日本語 café c++", Workspace: "/tmp/𐐀-search"}}, nil)
		}, tuishots.TypedKeys("café")...)},
		tuishots.State{Name: "no-match", View: sessionsShot(nil, tuishots.TypedKeys("zzz")...)},
		tuishots.State{Name: "transcript-searching", View: sessionsShot(func(m *Viewer) { searchable(m, daemon.SessionMatches{}, nil) }, tuishots.TypedKeys("ttl was")...)},
		tuishots.State{Name: "transcript-matches", View: searchedShot(daemon.SessionMatches{Next: "page 2", Excerpts: map[string]string{
			"live": "the cache ttl was racing the stamp, so a slow runner saw the entry expire",
			"week": "I read the folder picker spec twice and then went back to the notes on expiry:\n\x1b[31mthe TTL was\x1b[0m never written down anywhere",
		}}, nil, "ttl was")},
		tuishots.State{Name: "transcript-failed", View: searchedShot(daemon.SessionMatches{}, errors.New("daemon connection unavailable"), "warm")},
		tuishots.State{Name: "action-row", View: sessionsShot(func(m *Viewer) { m.focus("new") })},
		tuishots.State{Name: "preview-loading", View: sessionsShot(func(m *Viewer) { m.focus("week") })},
		tuishots.State{Name: "renaming", View: sessionsShot(nil, ctrl('r'))},
		tuishots.State{Name: "archive", View: sessionsShot(func(m *Viewer) { m.OpenArchive() })},
		tuishots.State{Name: "archive-confirm", View: sessionsShot(func(m *Viewer) { m.OpenArchive() }, ctrl('d'))},
		tuishots.State{Name: "archive-empty", View: sessionsShot(func(m *Viewer) {
			m.SetSessions([]daemon.Session{{ID: "pin", Title: "Only live session"}}, nil)
			m.OpenArchive()
		})},
		tuishots.State{Name: "filtered", View: sessionsShot(func(m *Viewer) {
			m.Filter = []daemon.FilterChip{{Token: "-is:worktree"}, {Token: "is:pinned", Typed: true}}
		})},
		tuishots.State{Name: "filtered-suggest", View: sessionsShot(func(m *Viewer) {
			m.Filter = []daemon.FilterChip{{Token: "-is:worktree"}}
			m.SearchInput.SetValue("auth is:")
			m.SearchInput.CursorEnd()
		})},
		tuishots.State{Name: "filter-menu", View: sessionsShot(func(m *Viewer) {
			m.Filter = []daemon.FilterChip{{Token: "-is:worktree"}, {Token: "is:pinned", Typed: true}}
			m.filterMenu = true
		})},
		tuishots.State{Name: "notice", View: sessionsShot(func(m *Viewer) {
			m.notice = "could not rename: the daemon refused the name"
		})},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New("/Users/dawn/proj/albedo")
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "empty", View: func(width, height int) string {
			m := sessionsModel(width, height, nil)
			m.SetSessions(nil, nil)
			return m.View()
		}},
		tuishots.State{Name: "confirm-enter", View: sessionsShot(func(m *Viewer) { m.OpenArchive() }, ctrl('d'), enter)},
		tuishots.State{Name: "long-scrolled", View: sessionsShot(func(m *Viewer) {
			m.SetSessions(manySessions(m.clock(), 30, false), nil)
			m.focus(fmt.Sprintf("s%02d", 29))
		})},
		tuishots.State{Name: "archive-several", View: sessionsShot(func(m *Viewer) {
			m.SetSessions(append(manySessions(m.clock(), 2, false), manySessions(m.clock(), 5, true)...), nil)
			m.OpenArchive()
		})},
		tuishots.State{Name: "machines", View: sessionsShot(func(m *Viewer) { paired(m); m.focus("desk1") })},
		tuishots.State{Name: "machines-new", View: sessionsShot(func(m *Viewer) { paired(m); m.focus("new@desk") })},
		tuishots.State{Name: "machines-saved", View: sessionsShot(func(m *Viewer) { paired(m); m.focus("fern1") })},
		tuishots.State{Name: "machines-reading", View: sessionsShot(func(m *Viewer) { paired(m); m.focus("fern1") }, enter)},
		tuishots.State{Name: "machines-refused", View: sessionsShot(func(m *Viewer) { paired(m); m.focus("desk1") }, ctrl('a'))},
		// The root model owns the I/O; these are what it leaves after a refusal.
		tuishots.State{Name: "rename-failed", View: sessionsRefused(func(m *Viewer) {
			m.notice = chrome.OperationError(errors.New("the session changed since the list loaded"), "Could not rename the session: ", "")
		}, append([]tea.Msg{ctrl('r')}, append(tuishots.TypedKeys(" again"), enter)...)...)},
		tuishots.State{Name: "archive-failed", View: sessionsRefused(func(m *Viewer) {
			m.Saving, m.notice = false, "Could not archive the session: daemon connection unavailable"
		}, ctrl('a'))},
	)
}

// sessionsRefused presses keys, then applies what the root model does when
// the daemon refuses what they asked for.
func sessionsRefused(refused func(*Viewer), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := sessionsModel(width, height, nil)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		refused(&m)
		return m.View()
	}
}

// manySessions is count sessions an hour apart, live or archived.
func manySessions(now time.Time, count int, archived bool) []daemon.Session {
	titles := []string{"Fix flaky warm test", "Read the folder picker spec", "Trim the quota footer", "Port the tree picker", "Bisect the ssh master drop"}
	prefix := "s"
	if archived {
		prefix = "a"
	}
	sessions := make([]daemon.Session, count)
	for i := range sessions {
		at := now.Add(-time.Duration(i+1) * time.Hour).Unix()
		sessions[i] = daemon.Session{ID: fmt.Sprintf("%s%02d", prefix, i), Title: titles[i%len(titles)], Model: "gpt-5", Workspace: "/Users/dawn/proj/albedo", LastAssistantAt: &at, Archived: archived, TranscriptCount: 4 + i}
	}
	return sessions
}

// sessionsModel is the list at a terminal size, with the fixtures every
// state shares, and setup applied before any keys.
func sessionsModel(width, height int, setup func(*Viewer)) Viewer {
	now := time.Date(2026, 9, 23, 12, 0, 0, 0, time.Local)
	recent, older := now.Add(-5*time.Minute).Unix(), now.Add(-3*24*time.Hour).Unix()
	m := viewerAt(now)
	m.SetSize(width, height)
	m.Fetch = func(string, string) (*daemon.HistoryPage, error) { return &daemon.HistoryPage{}, nil }
	m.SetSessions([]daemon.Session{
		{ID: "pin", Title: "Refactor the session viewer", Model: "claude-sonnet-4", Workspace: "/Users/dawn/proj/albedo", LastAssistantAt: &recent, Pinned: true, Cursor: &daemon.Cursor{}, TranscriptCount: 42},
		{ID: "live", Title: "Fix flaky warm test", Model: "gpt-5", Workspace: "/Users/dawn/proj/albedo", LastAssistantAt: &recent, Cursor: &daemon.Cursor{}, TranscriptCount: 9},
		{ID: "week", Title: "Read the folder picker spec", Model: "claude-opus-4", Workspace: "/Users/dawn/proj/other", LastAssistantAt: &older, TranscriptCount: 3},
		{ID: "old", Title: "Design notes for the archive", Model: "gpt-5", Workspace: "/Users/dawn/proj/albedo", Archived: true},
	}, nil)
	// The screen is open before anything acts on it: it has built its rows.
	m.Init()
	m.focus("live")
	m.previews["live"] = &cachedPreview{stamp: stampOf(m.raw[1]), entries: []transcript.Entry{
		{Kind: transcript.EntryUser, Text: "why does the warm test flake under load"},
		{Kind: transcript.EntryAssistant, Text: "the cache ttl was racing the stamp"},
	}}
	if setup != nil {
		setup(&m)
	}
	return m
}

// paired adds a machine that answers and one that is off, whose session was
// saved here.
func paired(m *Viewer) {
	now := m.clock()
	recent := now.Add(-20 * time.Minute).Unix()
	m.SetMachines([]Machine{
		{ID: "desk", Name: "desk", Online: true, Sessions: []daemon.Session{
			{ID: "desk1", Title: "Garden seeds page", Model: "qwen-flash", Workspace: "/home/dawn/garden", LastAssistantAt: &recent, TranscriptCount: 6},
		}},
		{ID: "fern", Name: "fern", Saved: []protocol.MeshReplica{{Session: "fern1", Owner: "fern", Name: "Relay retry", ReadOnly: true, SyncedAt: now.Add(-2 * time.Hour).Unix(), Count: new(int64(2))}}},
	})
	entries := []transcript.Entry{
		{Kind: transcript.EntryUser, Text: "make the relay retry back off"},
		{Kind: transcript.EntryAssistant, Text: "done: it waits twice as long after each failure"},
	}
	for _, id := range []string{"desk1", "fern1"} {
		s, _ := m.session(id)
		m.previews[id] = &cachedPreview{stamp: stampOf(s), entries: entries}
	}
}

// sessionsShot draws the list after setup and keys.
func sessionsShot(setup func(*Viewer), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := sessionsModel(width, height, setup)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.FilterOverlay(m.View())
	}
}

// searchable answers the viewer's transcript searches with one page.
func searchable(m *Viewer, page daemon.SessionMatches, err error) {
	m.Search = func(context.Context, daemon.SessionSearch, string) (daemon.SessionMatches, error) { return page, err }
}

// searchedShot draws the list after a transcript search has answered.
func searchedShot(page daemon.SessionMatches, err error, query string) func(width, height int) string {
	return func(width, height int) string {
		m := sessionsModel(width, height, func(m *Viewer) { searchable(m, page, err) })
		for _, key := range tuishots.TypedKeys(query) {
			m, _ = m.Update(key)
		}
		m, _ = m.Update(m.handleSearchDue(SearchDueMsg{request: m.search.request})())
		return m.View()
	}
}

func viewerAt(now time.Time) Viewer {
	m := New("/work/current")
	m.now = func() time.Time { return now }
	return m
}

func (m *Viewer) View() string                       { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
