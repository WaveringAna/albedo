package sessions

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

type askedSearch struct {
	ctx    context.Context
	text   string
	tokens string
	next   string
}

// searchViewer lists three sessions and records each search the daemon is asked.
func searchViewer(answer func(askedSearch) (daemon.SessionMatches, error)) (Viewer, *[]askedSearch) {
	m := viewerAt(time.Unix(1_700_000_000, 0))
	m.SetSize(100, 30)
	m.SetSessions([]daemon.Session{
		{ID: "a", Title: "auth rewrite", Workspace: "/work/a"},
		{ID: "b", Title: "billing", Workspace: "/work/b"},
		{ID: "c", Title: "cleanup", Workspace: "/work/c"},
	}, nil)
	m.Init()
	asked := &[]askedSearch{}
	m.Search = func(ctx context.Context, search daemon.SessionSearch, next string) (daemon.SessionMatches, error) {
		call := askedSearch{ctx, search.Text, strings.Join(search.Filter.Tokens(), " "), next}
		*asked = append(*asked, call)
		return answer(call)
	}
	return m, asked
}

func typed(m Viewer, text string) Viewer {
	for _, key := range tuishots.TypedKeys(text) {
		m, _ = m.Update(key)
	}
	return m
}

func listedIDs(m Viewer) []string {
	var ids []string
	for _, item := range m.Filtered {
		ids = append(ids, item.ID)
	}
	return ids
}

func TestTranscriptSearchWaitsForAPauseAndKeepsLocalRows(t *testing.T) {
	m, asked := searchViewer(func(askedSearch) (daemon.SessionMatches, error) {
		return daemon.SessionMatches{Excerpts: map[string]string{"c": "fix the auth\nheader"}}, nil
	})
	m = typed(m, "au")
	if m.search.request != nil {
		t.Fatal("searched transcripts for two characters")
	}
	m = typed(m, "t")
	early := SearchDueMsg{request: m.search.request}
	m = typed(m, "h")
	if got := listedIDs(m); !slices.Equal(got, []string{"a"}) {
		t.Fatalf("before the daemon answers, listed %q", got)
	}
	if _, cmd := m.Update(early); cmd != nil {
		t.Fatal("an earlier key's pause started a search")
	}
	m, read := m.Update(SearchDueMsg{request: m.search.request})
	m, _ = m.Update(read())
	if len(*asked) != 1 || (*asked)[0].text != "auth" || (*asked)[0].tokens != "-is:archived" {
		t.Fatalf("asked %+v", *asked)
	}
	if got := listedIDs(m); !slices.Equal(got, []string{"a", "c"}) {
		t.Fatalf("listed %q, want the local row and the transcript's", got)
	}
}

func TestTranscriptSearchDropsAStaleAnswer(t *testing.T) {
	m, asked := searchViewer(func(call askedSearch) (daemon.SessionMatches, error) {
		return daemon.SessionMatches{Excerpts: map[string]string{"b": call.text + " only", "c": call.text + "s twice"}}, nil
	})
	m = typed(m, "read")
	m, read := m.Update(SearchDueMsg{request: m.search.request})
	stale := read()
	m = typed(m, "s")
	m, _ = m.Update(stale)
	if got := listedIDs(m); len(got) != 0 {
		t.Fatalf("an answer to the old search listed %q", got)
	}

	// Once answered, a longer search keeps only the rows whose excerpt holds it.
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyBackspace})
	m, read = m.Update(SearchDueMsg{request: m.search.request})
	m, _ = m.Update(read())
	m = typed(m, "s")
	if got := listedIDs(m); !slices.Equal(got, []string{"c"}) {
		t.Fatalf("narrowing listed %q", got)
	}
	m, _ = m.Update(SearchDueMsg{request: m.search.request})
	if (*asked)[1].text != "read" {
		t.Fatalf("asked %+v", *asked)
	}
	m = typed(m, " is:archived ")
	if len(m.Found) != 0 {
		t.Fatalf("a changed filter kept %v", m.Found)
	}
}

func TestTheFirstPageReplacesRowsKeptFromTheLastSearch(t *testing.T) {
	m, _ := searchViewer(func(call askedSearch) (daemon.SessionMatches, error) {
		if call.text == "reads" {
			return daemon.SessionMatches{Excerpts: map[string]string{"b": "two reads", "c": "reads"}}, nil
		}
		// The transcript of b changed between the searches.
		return daemon.SessionMatches{Excerpts: map[string]string{"c": "reads"}}, nil
	})
	m = typed(m, "reads")
	m, read := m.Update(SearchDueMsg{request: m.search.request})
	m, _ = m.Update(read())
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyBackspace})
	if got := listedIDs(m); !slices.Equal(got, []string{"b", "c"}) {
		t.Fatalf("while the shorter search waits, listed %q", got)
	}
	m, read = m.Update(SearchDueMsg{request: m.search.request})
	m, _ = m.Update(read())
	if got := listedIDs(m); !slices.Equal(got, []string{"c"}) {
		t.Fatalf("after the shorter search, listed %q", got)
	}
}

func TestChangingTheSearchCancelsItsRead(t *testing.T) {
	started, ended := make(chan struct{}), make(chan error, 1)
	m, _ := searchViewer(func(call askedSearch) (daemon.SessionMatches, error) {
		close(started)
		<-call.ctx.Done()
		return daemon.SessionMatches{}, call.ctx.Err()
	})
	m = typed(m, "read")
	m, read := m.Update(SearchDueMsg{request: m.search.request})
	go func() { ended <- read().(SearchMsg).Err }()
	<-started
	m = typed(m, "s")
	if err := <-ended; !errors.Is(err, context.Canceled) {
		t.Fatalf("the replaced read ended with %v", err)
	}
	if m.search.err != nil {
		t.Fatal("the canceled read showed as a failure")
	}
}

func TestTranscriptSearchReadsOnFromTheLastRow(t *testing.T) {
	fail := true
	m, asked := searchViewer(func(call askedSearch) (daemon.SessionMatches, error) {
		switch {
		case call.next == "":
			return daemon.SessionMatches{Excerpts: map[string]string{"a": "the plan", "b": "a plan"}, Next: "two"}, nil
		case fail:
			fail = false
			return daemon.SessionMatches{}, errors.New("offline")
		}
		return daemon.SessionMatches{Excerpts: map[string]string{"c": "plan c"}}, nil
	})
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	m = typed(m, "plan")
	m, read := m.Update(SearchDueMsg{request: m.search.request})
	m, _ = m.Update(read())
	if m.search.request != nil {
		t.Fatal("read on before the highlight reached the last row")
	}
	m, read = m.Update(down)
	for _, want := range [][]string{{"a", "b"}, {"a", "b", "c"}} {
		if read == nil {
			t.Fatal("the last row did not read on")
		}
		m, _ = m.Update(read())
		if got := listedIDs(m); !slices.Equal(got, want) {
			t.Fatalf("listed %q, want %q", got, want)
		}
		if failed := strings.Contains(m.View(), "Could not search transcripts"); failed != (len(want) == 2) {
			t.Fatalf("listing %q, failure shown %v", want, failed)
		}
		m, read = m.Update(down)
	}
	if read != nil || len(*asked) != 3 {
		t.Fatalf("read past the last page: %+v", *asked)
	}
}

func TestArchiveSearchesArchivedTranscripts(t *testing.T) {
	m, asked := searchViewer(func(askedSearch) (daemon.SessionMatches, error) { return daemon.SessionMatches{}, nil })
	m = typed(m, "plan")
	m.OpenArchive()
	if m.search.request != nil {
		t.Fatal("opening the archive kept the list's search")
	}
	m = typed(m, "plan")
	_, read := m.Update(SearchDueMsg{request: m.search.request})
	read()
	if (*asked)[0].tokens != "is:archived" {
		t.Fatalf("asked %+v", *asked)
	}
}

func TestMatchedTranscriptTextIsPlainAndShowsItsMatch(t *testing.T) {
	excerpt := strings.Repeat("界 before ", 30) + "\x1b]0;owned\a\x1b[31mDuplicated\r\n\u202ereads\x1b[0m after"
	m, _ := searchViewer(func(askedSearch) (daemon.SessionMatches, error) {
		return daemon.SessionMatches{Excerpts: map[string]string{"b": excerpt}}, nil
	})
	m = typed(m, "duplicated reads")
	m, read := m.Update(SearchDueMsg{request: m.search.request})
	m, _ = m.Update(read())
	for _, width := range []int{12, 40, 100, 200} {
		m.SetSize(width, 30)
		view := m.View()
		if strings.ContainsAny(view, "\a\r\u202e") || strings.Contains(view, "\x1b]") || strings.Contains(view, "owned") {
			t.Fatalf("width %d: the excerpt's controls reached the terminal: %q", width, view)
		}
		if width >= 100 && !strings.Contains(ansi.Strip(view), "Duplicated reads") {
			t.Fatalf("width %d: the match is not shown:\n%s", width, ansi.Strip(view))
		}
	}
}
