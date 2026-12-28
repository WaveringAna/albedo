// Session discovery, folders and attachment tests exercise the client inputs
// and responses at the daemon boundary with a controlled HTTP peer.
package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalui/presentation"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

// tokenMeaning is what each spelling of a filter token asks for, the model
// ParseSessionQuery is checked against: field, then the value it asks for.
var tokenMeaning = map[string]struct {
	field string
	value bool
}{
	"is:worktree":  {"worktree", true},
	"-is:worktree": {"worktree", false},
	"is:wt":        {"worktree", true},
	"-is:wt":       {"worktree", false},
	"IS:Worktree":  {"worktree", true},
	"is:pinned":    {"pinned", true},
	"-is:pinned":   {"pinned", false},
	"is:archived":  {"archived", true},
	"-is:archived": {"archived", false},
	"is:children":  {"children", true},
	"-is:children": {"children", false},
	"IS:Children":  {"children", true},
	"is:empty":     {"empty", true},
	"-is:empty":    {"empty", false},
}

// notTokens look like tokens and stay text.
var notTokens = []string{"is:bogus", "-pinned", "is:", "wt", "is:worktree:x", "fix", "auth", "bug"}

func asked(f SessionFilter) map[string]bool {
	out := map[string]bool{}
	for name, value := range map[string]*bool{"worktree": f.Worktree, "pinned": f.Pinned, "archived": f.Archived, "children": f.Children, "empty": f.Empty} {
		if value != nil {
			out[name] = *value
		}
	}
	return out
}

func TestParseSessionQueryTakesOnlyKnownTokens(t *testing.T) {
	spellings := make([]string, 0, len(tokenMeaning))
	for spelling := range tokenMeaning {
		spellings = append(spellings, spelling)
	}
	slices.Sort(spellings)
	property.Check(t, func(r *rapid.T) {
		words := rapid.SliceOfN(rapid.SampledFrom(append(spellings, notTokens...)), 0, 8).Draw(r, "words")
		var text []string
		want := map[string]bool{}
		for _, word := range words {
			if meaning, ok := tokenMeaning[word]; ok {
				want[meaning.field] = meaning.value
			} else {
				text = append(text, word)
			}
		}
		gotText, filter := ParseSessionQuery(strings.Join(words, "  "))
		if gotText != strings.Join(text, " ") {
			r.Fatalf("text %q, want %q", gotText, strings.Join(text, " "))
		}
		got := asked(filter)
		if !maps.Equal(got, want) {
			r.Fatalf("filter %v, want %v", got, want)
		}
	})
}

func TestTypedFilterReplacesOnlyTheFieldsItNames(t *testing.T) {
	filter := rapid.Custom(func(r *rapid.T) SessionFilter {
		var f SessionFilter
		for _, field := range sessionFilterFields(&f) {
			if rapid.Bool().Draw(r, "named") {
				*field = new(rapid.Bool().Draw(r, "value"))
			}
		}
		return f
	})
	property.Check(t, func(r *rapid.T) {
		base, typed := filter.Draw(r, "base"), filter.Draw(r, "typed")
		before := asked(base)
		want := asked(base)
		maps.Copy(want, asked(typed))
		got := asked(base.Over(typed))
		if !maps.Equal(got, want) {
			r.Fatalf("over %v, want %v", got, want)
		}
		if after := asked(base); !maps.Equal(before, after) {
			r.Fatalf("Over changed the filter it started from: %v, was %v", after, before)
		}
	})
}

func TestAppliedFilterKeepsSavedDefaultsOnlyWhileTheQueryKeepsThem(t *testing.T) {
	_, saved := ParseSessionQuery("-is:worktree -is:archived")
	for _, tc := range []struct {
		name   string
		search string
		typed  string
		want   string
	}{
		{"an empty query keeps the saved filter", "", "", "-is:worktree -is:archived"},
		{"searching drops the saved filter", "auth", "", ""},
		{"a typed token still applies while searching", "auth", "-is:worktree", "-is:worktree"},
		{"children drops the saved worktree default", "", "is:children", "is:children"},
		{"children left out keeps the saved filter", "", "-is:children", "-is:worktree -is:archived -is:children"},
		{"a typed token combines with the saved filter", "", "is:pinned", "-is:worktree is:pinned -is:archived"},
	} {
		_, typed := ParseSessionQuery(tc.typed)
		if got := strings.Join(AppliedFilter(saved, typed, tc.search).Tokens(), " "); got != tc.want {
			t.Errorf("%s: applied %q, want %q", tc.name, got, tc.want)
		}
	}

	// The menu toggles against what a query is actually under.
	_, none := ParseSessionQuery("")
	if !InheritedDefaults(saved, none, "auth").Equal(SessionFilter{}) {
		t.Errorf("searching inherited %q, want nothing", InheritedDefaults(saved, none, "auth").Tokens())
	}
	if !InheritedDefaults(saved, none, "").Equal(saved) {
		t.Errorf("an empty query inherited %q, want the saved filter", InheritedDefaults(saved, none, "").Tokens())
	}
}

func TestSuggestSessionTokensAt(t *testing.T) {
	for _, tc := range []struct {
		query  string
		want   []string
		cursor int
		span   [2]int
	}{
		{"", nil, 0, [2]int{0, 0}},
		{"auth", nil, 4, [2]int{0, 0}},
		{"i", nil, 1, [2]int{0, 0}},
		{"is", []string{"is:worktree", "is:pinned", "is:archived", "is:children", "is:empty"}, 2, [2]int{0, 2}},
		{"auth is:", []string{"is:worktree", "is:pinned", "is:archived", "is:children", "is:empty"}, 10, [2]int{5, 8}},
		{"-", []string{"-is:worktree", "-is:pinned", "-is:archived", "-is:children", "-is:empty"}, 1, [2]int{0, 1}},
		{"is:c", []string{"is:children"}, 4, [2]int{0, 4}},
		{"-is:w", []string{"-is:worktree"}, 5, [2]int{0, 5}},
		{"is:wt", []string{"is:worktree"}, 5, [2]int{0, 5}},
		{"is:worktree", nil, 11, [2]int{0, 0}},
		{"is:worktree ", nil, 12, [2]int{0, 0}},
		{"auth is:p bug", []string{"is:pinned"}, 9, [2]int{5, 9}},
	} {
		start, end, items := SuggestSessionTokensAt(tc.query, tc.cursor)
		var got []string
		for _, item := range items {
			got = append(got, item.Token)
		}
		if !slices.Equal(got, tc.want) || [2]int{start, end} != tc.span {
			t.Errorf("SuggestSessionTokensAt(%q, %d) = ([%d:%d] %q), want ([%d:%d] %q)", tc.query, tc.cursor, start, end, got, tc.span[0], tc.span[1], tc.want)
		}
	}

	clean, pos := RemoveSessionSpan("auth is:w bug", 5, 9)
	if clean != "auth bug" || pos != 5 {
		t.Fatalf("RemoveSessionSpan mid = (%q, %d), want (%q, 5)", clean, pos, "auth bug")
	}
	clean, pos = RemoveSessionSpan("auth is:w", 5, 9)
	if clean != "auth " || pos != 5 {
		t.Fatalf("RemoveSessionSpan end = (%q, %d), want (%q, 5)", clean, pos, "auth ")
	}
	clean, promoted, _, changed := ExtractCompletedTokens("auth is:worktree ")
	if !changed || clean != "auth " || promoted.Worktree == nil || !*promoted.Worktree {
		t.Fatalf("ExtractCompletedTokens = (%v, %q, %+v)", changed, clean, promoted)
	}
}

func TestToggleFilterState(t *testing.T) {
	_, def := ParseSessionQuery("-is:worktree")
	var f SessionFilter
	f, _, added := f.ToggleToken("is:worktree", def)
	if !added || f.Worktree == nil || !*f.Worktree {
		t.Fatalf("first ToggleToken(is:worktree) = (%+v, %v)", f, added)
	}
	f, _, added = f.ToggleToken("-is:worktree", def)
	if added || f.Worktree != nil {
		t.Fatalf("ToggleToken(-is:worktree) should revert to nil under -is:worktree default, got (%+v, %v)", f, added)
	}
	f, _, added = f.ToggleToken("is:pinned", def)
	if !added || f.Pinned == nil || !*f.Pinned {
		t.Fatalf("ToggleToken(is:pinned) = (%+v, %v)", f, added)
	}
	f, _, added = f.ToggleToken("is:pinned", def)
	if added || f.Pinned != nil {
		t.Fatalf("second ToggleToken(is:pinned) should clear, got (%+v, %v)", f, added)
	}
}

func TestCompletedTokenBeforeEmSpace(t *testing.T) {
	clean, filter, order, changed := ExtractCompletedTokens("is:pinned\u2003")
	if !changed || clean != "" || filter.Pinned == nil || !*filter.Pinned || !slices.Equal(order, []int{1}) {
		t.Fatalf("got clean=%q, filter=%v, order=%v, changed=%v", clean, asked(filter), order, changed)
	}
}

func TestPromoteCompletedFilterWords(t *testing.T) {
	property.Check(t, func(r *rapid.T) {
		space := rapid.SampledFrom([]string{" ", "\t", "\u0085", "\u00a0", "\u2003", "\u3000"}).Draw(r, "separator")
		words := rapid.SliceOfN(rapid.SampledFrom([]string{"is:wt", "-is:worktree", "is:pinned", "-is:pinned", "is:archived", "is:children", "-is:children", "is:empty", "-is:empty", "café", "Å"}), 1, 12).Draw(r, "words")
		trailing := rapid.Bool().Draw(r, "completed")
		query := strings.Join(words, space)
		if trailing {
			query += space
		}
		var kept []string
		var order []int
		want := map[string]bool{}
		for i, word := range words {
			meaning, known := tokenMeaning[word]
			if !known || (i == len(words)-1 && !trailing) {
				kept = append(kept, word)
				continue
			}
			order = append(order, slices.Index([]string{"worktree", "pinned", "archived", "children", "empty"}, meaning.field))
			want[meaning.field] = meaning.value
		}
		text := query
		if len(order) > 0 {
			text = strings.Join(kept, " ")
			if text != "" && trailing {
				text += " "
			}
		}
		got, filter, indices, changed := ExtractCompletedTokens(query)
		if got != text || !maps.Equal(asked(filter), want) || !slices.Equal(indices, order) || changed != (len(order) > 0) {
			r.Fatalf("%q: got (%q, %v, %v, %t), want (%q, %v, %v, %t)", query, got, asked(filter), indices, changed, text, want, order, len(order) > 0)
		}
	})
}

// summary is the least a listing may carry for one session. A generated type
// writes nulls where its lists are empty, so the lists are filled in after.
func summary(t *testing.T, id string) map[string]any {
	t.Helper()
	raw, err := json.Marshal(protocol.SessionSummary{
		ID:       id,
		RootID:   id,
		Activity: protocol.Activity{ObservedAt: "2026-01-01T00:00:00Z"},
		Status:   protocol.SessionStatus{Phase: "idle"},
	})
	if err != nil {
		t.Fatal(err)
	}
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatal(err)
	}
	out["activity"].(map[string]any)["lines"] = []any{}
	out["current_progress"] = []any{}
	return out
}

func TestSearchSessionsReadsOnePage(t *testing.T) {
	var queries []string
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.URL.Path == "/server" {
			_, _ = writer.Write([]byte(readyServer))
			return
		}
		queries = append(queries, request.URL.Query().Encode())
		matched := summary(t, "transcript")
		matched["search_match"] = "the duplicated reads"
		_ = json.NewEncoder(writer).Encode(map[string]any{"items": []any{matched, summary(t, "title")}, "next": "page-3"})
	}))
	defer server.Close()
	snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}
	conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return snapshot, nil })
	defer conn.HTTPClient().CloseIdleConnections()

	_, filter := ParseSessionQuery("-is:archived")
	matches, err := SearchSessions(context.Background(), conn, SessionSearch{Text: "duplicated reads", Filter: filter}, "page-2")
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"archived=false&limit=50&next=page-2&search=duplicated+reads"}; !slices.Equal(queries, want) {
		t.Errorf("asked %q, want %q", queries, want)
	}
	if want := map[string]string{"transcript": "the duplicated reads", "title": ""}; matches.Next != "page-3" || !maps.Equal(matches.Excerpts, want) {
		t.Errorf("found %+v", matches)
	}
}

func TestListSessionsUnderAddsThePinnedSessionsAFilterWouldDrop(t *testing.T) {
	var mu sync.Mutex
	var queries []string
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.URL.Path == "/server" {
			_, _ = writer.Write([]byte(readyServer))
			return
		}
		mu.Lock()
		queries = append(queries, request.URL.Query().Encode())
		mu.Unlock()
		items := []any{summary(t, "plain")}
		if request.URL.Query().Get("pinned") == "true" {
			items = append(items, summary(t, "pin"))
		}
		_ = json.NewEncoder(writer).Encode(map[string]any{"items": items, "next": nil})
	}))
	defer server.Close()
	snapshot := ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}
	conn := NewConnection(snapshot, func(context.Context) (ConnectionSnapshot, error) { return snapshot, nil })
	defer conn.HTTPClient().CloseIdleConnections()

	for name, test := range map[string]struct {
		query    string
		keepPins bool
		asked    []string
		listing  []string
	}{
		"nothing asked":                        {"", true, []string{"limit=200"}, []string{"plain"}},
		"worktrees left out":                   {"-is:worktree", true, []string{"limit=200&worktree=false", "limit=200&pinned=true"}, []string{"plain", "pin"}},
		"left out and typed":                   {"-is:worktree", false, []string{"limit=200&worktree=false"}, []string{"plain"}},
		"only worktrees":                       {"is:wt", true, []string{"limit=200&worktree=true"}, []string{"plain"}},
		"unarchived keeps pins unarchived":     {"-is:worktree -is:archived", true, []string{"archived=false&limit=200&worktree=false", "archived=false&limit=200&pinned=true"}, []string{"plain", "pin"}},
		"an archive stays exact":               {"-is:worktree is:archived", true, []string{"archived=true&limit=200&worktree=false"}, []string{"plain"}},
		"pinned stays asked":                   {"-is:worktree is:pinned", true, []string{"limit=200&pinned=true&worktree=false"}, []string{"plain", "pin"}},
		"only an unpinned list":                {"-is:pinned", true, []string{"limit=200&pinned=false"}, []string{"plain"}},
		"only empty":                           {"is:empty", true, []string{"empty=true&limit=200"}, []string{"plain"}},
		"empty left out":                       {"-is:empty", true, []string{"empty=false&limit=200", "limit=200&pinned=true"}, []string{"plain", "pin"}},
		"worktree and empty leave out pins":    {"-is:worktree -is:empty", true, []string{"empty=false&limit=200&worktree=false", "limit=200&pinned=true"}, []string{"plain", "pin"}},
		"default exclusions keep pinned empty": {"-is:children -is:empty", true, []string{"children=false&empty=false&limit=200", "limit=200&pinned=true"}, []string{"plain", "pin"}},
		"only children":                        {"is:children", true, []string{"children=true&limit=200"}, []string{"plain"}},
		"children left out":                    {"-is:children", true, []string{"children=false&limit=200", "limit=200&pinned=true"}, []string{"plain", "pin"}},
	} {
		queries = nil
		_, filter := ParseSessionQuery(test.query)
		sessions, err := ListSessionsUnder(context.Background(), conn, filter, test.keepPins)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		var ids []string
		for _, session := range sessions {
			ids = append(ids, session.ID)
		}
		if !slices.Equal(queries, test.asked) || !slices.Equal(ids, test.listing) {
			t.Errorf("%s: asked %q listed %q, want %q and %q", name, queries, ids, test.asked, test.listing)
		}
	}
}

// Host polling must address the probe target, not search known hosts. A
// controlled server makes the initial probing state deterministic.

func TestWarmHostPollsUnconfiguredTarget(t *testing.T) {
	for _, target := range []string{"new-host", "ana@new-host", "[::1]"} {
		t.Run(target, func(t *testing.T) {
			var probed atomic.Bool
			connection := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				host := map[string]any{
					"target": target, "state": "ready", "detail": nil,
					"os": nil, "architecture": nil, "home": nil,
					"observed_at": nil, "authentication": nil,
				}
				switch {
				case r.Method == http.MethodPost && r.URL.Path == "/hosts/"+target+"/probe":
					probed.Store(true)
					host["state"] = "probing"
					w.WriteHeader(http.StatusAccepted)
					_ = json.NewEncoder(w).Encode(host)
				case r.Method == http.MethodGet && r.URL.Path == "/hosts":
					if r.URL.Query().Get("target") == "" {
						_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}, "next": nil})
						return
					}
					if !probed.Load() || r.URL.Query().Get("target") != target {
						t.Errorf("unexpected host lookup: probed=%v query=%s", probed.Load(), r.URL.RawQuery)
					}
					_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{host}, "next": nil})
				default:
					t.Errorf("unexpected request: %s %s", r.Method, r.URL)
					http.NotFound(w, r)
				}
			})
			known, err := ListHosts(t.Context(), connection)
			if err != nil || len(known) != 0 {
				t.Fatalf("unconfigured host appeared in listing: %+v, %v", known, err)
			}
			// The deadline only bounds a hang; the probe settles on the
			// first poll.
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			status, err := WarmHost(ctx, connection, target)
			if err != nil || status.Host != target || status.State != "ready" {
				t.Fatalf("unconfigured probe did not settle: %+v, %v", status, err)
			}
		})
	}
}

// The HTTP adapter must preserve date units across metadata and stream consumers.
// A controlled peer supplies subsecond dates that ordinary daemon timestamps
// cannot deterministically place relative to the presentation clock.

func TestMetadataDatesProduceCorrectAges(t *testing.T) {
	activity := time.Date(2026, 9, 20, 12, 30, 0, 123456789, time.UTC)
	conn := controlledEventsConnection(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/sessions/s":
			session := canonicalSession("s", generationA, 0)
			session["activity_at"] = activity.Format(time.RFC3339Nano)
			_ = json.NewEncoder(w).Encode(session)
		case "/workspaces":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"directory": "/work", "parent": "/", "home": "/home", "host": nil, "next": nil,
				"items": []any{map[string]any{"name": "project", "location": "/work/project", "vcs": "git", "modified_at": activity.Format(time.RFC3339Nano), "hidden": false}},
				"preview": map[string]any{
					"repository":            map[string]any{"kind": "git", "root": "/work", "branch": "main", "revision": "revision", "dirty": false, "added": 0, "modified": 0, "removed": 0, "changed": 0, "touched_at": activity.Format(time.RFC3339Nano)},
					"repository_diagnostic": nil, "languages": []any{}, "tree": []any{}, "more": 0,
				},
			})
		default:
			t.Errorf("unexpected request: %s", r.URL)
		}
	}, func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		session := canonicalSession("s", generationA, 0)
		session["activity_at"] = activity.Format(time.RFC3339Nano)
		session["usage"].(map[string]any)["observed_at"] = activity.Format(time.RFC3339Nano)
		stream.Batch(map[string]any{"generation": generationA, "cursor": 0, "snapshot": session, "events": []any{map[string]any{"type": "reset", "data": map[string]any{"reason": "initial"}}}})
	})
	session, err := GetSession(t.Context(), conn, "s")
	if err != nil {
		t.Fatal(err)
	}
	folders, err := ListFolders(t.Context(), conn, "/work")
	if err != nil {
		t.Fatal(err)
	}
	repo, err := FolderRepo(t.Context(), conn, "/work")
	if err != nil || repo == nil {
		t.Fatalf("repository: %v, %v", repo, err)
	}
	if len(folders.Entries) != 1 {
		t.Fatalf("folders: %v", folders.Entries)
	}
	now := activity.Add(72 * time.Hour)
	for name, timestamp := range map[string]*int64{"session": session.LastAssistantAt, "folder": &folders.Entries[0].Modified, "repository": repo.Touched} {
		if age := presentation.AssistantAge(timestamp, now); age != "3d ago" {
			t.Errorf("%s date produced %q", name, age)
		}
	}
	var observedAt *string
	if err := NewChatClient(conn, "s").Stream(t.Context(), 0, func(event StreamEvent) error {
		if event.Type == EventUsage {
			observedAt = event.Usage.ObservedAt
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if stamp := timestampMilliseconds(value(observedAt)); stamp == nil || *stamp != activity.UnixMilli() {
		t.Fatalf("usage lost its millisecond timestamp: %q", value(observedAt))
	}
}

func TestPersonaRequestsUseScopedRoutesAndObservedETags(t *testing.T) {
	var requests []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests = append(requests, r.Method+" "+r.URL.RequestURI())
		switch r.Method {
		case http.MethodGet:
			w.Header().Set("ETag", `"persona-1"`)
			if r.URL.Path == "/extensions/personas/items/reviewer/export" {
				_ = json.NewEncoder(w).Encode(map[string]string{"filename": "reviewer.md", "content": "# Reviewer"})
				return
			}
			if r.URL.Path == "/extensions/personas/items/reviewer" {
				_ = json.NewEncoder(w).Encode(map[string]any{"id": "reviewer", "revision": 1, "name": "Reviewer", "description": "", "workspace": "/work/a", "model": nil, "effort": nil, "source": "/work/a/.albedo/personas/reviewer.md", "instructions": "Look carefully", "includes": []string{}, "archived": false})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{}})
		case http.MethodPost:
			var body protocol.PersonaImport
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Fatal(err)
			}
			if body.Path != "/tmp/reviewer.md" || body.Workspace != "/work/a" {
				t.Errorf("import payload %+v", body)
			}
			if r.Header.Get("If-Match") != `"persona-1"` {
				t.Errorf("missing observed If-Match: %q", r.Header.Get("If-Match"))
			}
			w.Header().Set("ETag", `"persona-2"`)
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "reviewer", "revision": 2, "name": "Reviewer", "description": "", "workspace": "/work/a", "model": nil, "effort": nil, "source": "/work/a/.albedo/personas/reviewer.md", "instructions": "Look carefully", "includes": []string{}, "archived": false})
		case http.MethodDelete:
			if r.Header.Get("If-Match") != `"persona-2"` {
				t.Errorf("missing observed delete condition")
			}
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer server.Close()
	conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if _, err := ListPersonas(t.Context(), conn, "/work/a"); err != nil {
		t.Fatal(err)
	}
	_, etag, err := GetPersona(t.Context(), conn, "/work/a", "reviewer")
	if err != nil || etag != `"persona-1"` {
		t.Fatalf("detail etag %q: %v", etag, err)
	}
	exported, err := ExportPersona(t.Context(), conn, "/work/a", "reviewer")
	if err != nil || exported.Filename != "reviewer.md" {
		t.Fatalf("export %+v: %v", exported, err)
	}
	_, next, err := ImportPersona(t.Context(), conn, "/work/a", "/tmp/reviewer.md", etag)
	if err != nil || next != `"persona-2"` {
		t.Fatalf("import etag %q: %v", next, err)
	}
	if err = ArchivePersona(t.Context(), conn, "/work/a", "reviewer", next); err != nil {
		t.Fatal(err)
	}
	want := []string{"GET /extensions/personas/items?workspace=%2Fwork%2Fa", "GET /extensions/personas/items/reviewer?workspace=%2Fwork%2Fa", "GET /extensions/personas/items/reviewer/export?workspace=%2Fwork%2Fa", "POST /extensions/personas/import", "DELETE /extensions/personas/items/reviewer?workspace=%2Fwork%2Fa"}
	if len(requests) != len(want) {
		t.Fatalf("requests %q", requests)
	}
	for i := range want {
		if requests[i] != want[i] {
			t.Errorf("request %d = %q, want %q", i, requests[i], want[i])
		}
	}
}

// A real daemon emits valid reload outcomes; these transport fixtures catch a
// local wrapper bypassing the generated protocol's required-field validation.
func TestPersonaReloadRejectsMalformedWireOutcomes(t *testing.T) {
	for _, body := range []string{`{}`, `{"imported":null,"unchanged":[],"conflicts":[],"errors":[]}`, `{"imported":[],"unchanged":[],"conflicts":[{}],"errors":[]}`} {
		t.Run(body, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write([]byte(body))
			}))
			defer server.Close()
			conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
			if _, err := ReloadPersonas(t.Context(), conn, "/work/a"); err == nil {
				t.Fatal("catalog reload accepted malformed outcome")
			}
			if _, err := ReloadSession(t.Context(), conn, "session", ReloadRequest{Target: new("personas")}); err == nil {
				t.Fatal("session reload accepted malformed persona outcome")
			}
		})
	}
}

// Only the wire boundary can catch sending the catalog lookup workspace rather
// than the selected definition's scope, or issuing an unconditioned save.
func TestPersonaSaveUsesExactScopeAndConditionWithoutRecovery(t *testing.T) {
	for _, tc := range []struct {
		name, workspace, observed, code string
		status                          int
	}{
		{name: "create global", status: http.StatusOK},
		{name: "replace workspace", workspace: "/work/β?a=b&c", observed: `"persona-5"`, status: http.StatusOK},
		{name: "stale revision", observed: `"persona-2"`, code: "precondition_failed", status: http.StatusPreconditionFailed},
		{name: "stale authentication", observed: `"persona-5"`, code: "authentication_required", status: http.StatusUnauthorized},
	} {
		t.Run(tc.name, func(t *testing.T) {
			model := "codex/test"
			draft := PersonaWrite{
				Workspace: "/not the authoritative scope", Name: "Reviewer", Description: "Checks changes",
				Model: &model, Body: "Inspect the diff.\r\n", Includes: []string{"baseline.md", "../notes/review.md"},
			}
			if tc.observed == "" {
				draft.Includes = nil
			}
			wantPayload := draft
			wantPayload.Workspace = tc.workspace
			if wantPayload.Includes == nil {
				wantPayload.Includes = []string{}
			}
			var calls, rediscoveries atomic.Int32
			conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if r.Method != http.MethodPut || r.URL.RequestURI() != "/extensions/personas/items/reviewer" {
					t.Errorf("unexpected route: %s %s", r.Method, r.URL.RequestURI())
				}
				wantNone := ""
				if tc.observed == "" {
					wantNone = "*"
				}
				if r.Header.Get("If-Match") != tc.observed || r.Header.Get("If-None-Match") != wantNone {
					t.Errorf("incorrect preconditions: If-Match %q, If-None-Match %q", r.Header.Get("If-Match"), r.Header.Get("If-None-Match"))
				}
				var sent PersonaWrite
				if err := json.NewDecoder(r.Body).Decode(&sent); err != nil || !reflect.DeepEqual(sent, wantPayload) {
					t.Errorf("payload %+v, want %+v: %v", sent, wantPayload, err)
				}
				if tc.status != http.StatusOK {
					testwire.WriteProblem(w, tc.status, tc.code, "fixture refusal")
					return
				}
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("ETag", `"persona-6"`)
				_ = json.NewEncoder(w).Encode(savedPersonaFixture(tc.workspace))
			})
			conn.endpoint.rediscover = func(context.Context) (ConnectionSnapshot, error) {
				rediscoveries.Add(1)
				return ConnectionSnapshot{}, errors.New("unexpected rediscovery")
			}
			saved, nextETag, err := SavePersona(t.Context(), conn, tc.workspace, "reviewer", tc.observed, draft)
			if tc.status == http.StatusOK {
				if err != nil || nextETag != `"persona-6"` || !reflect.DeepEqual(saved, savedPersonaFixture(tc.workspace)) {
					t.Fatalf("saved %+v with %q: %v", saved, nextETag, err)
				}
			} else if api, ok := errors.AsType[*APIError](err); !ok || api.StatusCode != tc.status || api.Code != tc.code || nextETag != "" {
				t.Fatalf("expected unretried %d %s refusal, got %v and ETag %q", tc.status, tc.code, err, nextETag)
			}
			if calls.Load() != 1 || rediscoveries.Load() != 0 {
				t.Fatalf("save issued %d requests and %d rediscoveries", calls.Load(), rediscoveries.Load())
			}
		})
	}
}

// A missing validator intentionally violates the daemon's successful response
// contract. The caller must reconcile rather than assume it can replace a head.
func TestPersonaSaveMissingResponseETagIsUncertain(t *testing.T) {
	conn := uncheckedConnection(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(savedPersonaFixture(""))
	})
	_, nextETag, err := SavePersona(t.Context(), conn, "", "reviewer", "", PersonaWrite{Name: "Reviewer", Body: "Inspect the diff."})
	protocolErr, invalid := errors.AsType[*ProtocolError](err)
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); !uncertain || !invalid || protocolErr.Code != "invalid_response" || nextETag != "" {
		t.Fatalf("save without response ETag yielded %q, %T: %v", nextETag, err, err)
	}
}

func TestPersonaCreationDefaultsSerializeOnlyWhenSelectedAndRespectExplicitModel(t *testing.T) {
	effort := "high"
	for _, test := range []struct {
		wantProvider any
		wantModel    any
		wantEffort   any
		name         string
		personaModel string
		provider     string
		model        string
		selected     bool
		explicit     bool
	}{
		{name: "no persona selected", personaModel: "codex/gpt-6.1-sol"},
		{name: "qualified human default", selected: true, personaModel: "codex/gpt-6.1-sol", wantProvider: "codex", wantModel: "gpt-6.1-sol", wantEffort: "high"},
		{name: "bare human default keeps profile", selected: true, personaModel: "gpt-6.1-sol", wantModel: "gpt-6.1-sol", wantEffort: "high"},
		{name: "explicit creation model wins", selected: true, explicit: true, personaModel: "codex/gpt-6.1-sol", provider: "anthropic", model: "claude-sonnet", wantProvider: "anthropic", wantModel: "claude-sonnet", wantEffort: "high"},
	} {
		t.Run(test.name, func(t *testing.T) {
			request := CreateSessionRequest{Workspace: "/project"}
			if test.explicit {
				request.Provider, request.Model = test.provider, test.model
			}
			if test.selected {
				definition := PersonaDefinition{Model: &test.personaModel, Effort: &effort}
				if err := ApplyPersonaDefaults(definition, &request, test.explicit); err != nil {
					t.Fatal(err)
				}
			}
			payload := captureCreationPayload(t, request)
			if payload["provider_profile"] != test.wantProvider || payload["model"] != test.wantModel || payload["effort"] != test.wantEffort {
				t.Fatalf("creation payload defaults = profile:%v model:%v effort:%v", payload["provider_profile"], payload["model"], payload["effort"])
			}
		})
	}
}

func captureCreationPayload(t *testing.T, request CreateSessionRequest) map[string]any {
	t.Helper()
	var payload map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPut || !strings.HasPrefix(r.URL.Path, "/sessions/") {
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
		}
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			t.Errorf("decode create payload: %v", err)
		}
		testwire.WriteProblem(w, http.StatusBadRequest, "captured", "payload captured")
	}))
	defer server.Close()
	conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if _, err := CreateSession(t.Context(), conn, request); err == nil {
		t.Fatal("expected the payload-capture refusal")
	}
	return payload
}

func TestSelectSessionPersonaDefaultsPatchModelOnlyOnOptIn(t *testing.T) {
	for _, modelCase := range []struct {
		name        string
		model       string
		wantModel   string
		wantProfile string
	}{
		{name: "qualified", model: "codex/gpt-6.1-sol", wantProfile: "codex", wantModel: "gpt-6.1-sol"},
		{name: "bare", model: "gpt-6.1-sol", wantModel: "gpt-6.1-sol"},
	} {
		for _, applyDefaults := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/defaults-%v", modelCase.name, applyDefaults), func(t *testing.T) {
				var patch map[string]any
				server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					switch {
					case r.Method == http.MethodGet && r.URL.Path == "/extensions/personas/items/reviewer":
						w.Header().Set("ETag", `"persona-1"`)
						_ = json.NewEncoder(w).Encode(map[string]any{
							"id": "reviewer", "revision": 1, "name": "Reviewer", "description": "",
							"workspace": "/project", "model": modelCase.model, "effort": "high",
							"source": "/project/.albedo/personas/reviewer.md", "instructions": "Review carefully",
							"includes": []string{}, "archived": false, "compaction": nil,
						})
					case r.Method == http.MethodPatch && r.URL.Path == "/sessions/session/configuration":
						if err := json.NewDecoder(r.Body).Decode(&patch); err != nil {
							t.Errorf("decode configuration patch: %v", err)
						}
						_ = json.NewEncoder(w).Encode(map[string]any{
							"application": map[string]any{"desired_revision": "composition-1", "loaded_revision": nil, "needs_reload": true},
							"resource": map[string]any{
								"etag": `"next"`, "url": "/sessions/session/configuration",
								"value": map[string]any{
									"assistant_name": "Reviewer", "effort": "high", "fast": false, "id": "session",
									"model": "gpt-6.1-sol", "name": nil,
									"preferences": map[string]any{"archived": false, "pin_order": nil, "pinned": false},
									"prompts":     nil, "provider_profile": "codex", "revision": "config-2",
									"selection": map[string]any{"extensions": map[string]any{}, "instructions": map[string]any{}, "mcp": map[string]any{}, "skills": map[string]any{}},
									"workspace": "/project", "context_window": nil, "cyber_access": nil,
								},
							},
						})
					default:
						t.Errorf("unexpected request %s %s", r.Method, r.URL)
						http.NotFound(w, r)
					}
				}))
				defer server.Close()
				conn := NewConnection(ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
				session := Session{ID: "session", Workspace: "/project", ETag: `"old"`}
				if _, err := SelectSessionPersona(t.Context(), conn, session, "reviewer", applyDefaults); err != nil {
					t.Fatal(err)
				}
				if applyDefaults {
					if got := patch["model"]; got != modelCase.wantModel {
						t.Errorf("model = %v, want %s", got, modelCase.wantModel)
					}
					if modelCase.wantProfile != "" {
						if got := patch["provider_profile"]; got != modelCase.wantProfile {
							t.Errorf("provider_profile = %v, want %s", got, modelCase.wantProfile)
						}
					} else if _, exists := patch["provider_profile"]; exists {
						t.Errorf("bare model patch inferred provider_profile=%v", patch["provider_profile"])
					}
					if got := patch["effort"]; got != "high" {
						t.Errorf("effort = %v, want high", got)
					}
				} else {
					for _, field := range []string{"provider_profile", "model", "effort"} {
						if _, exists := patch[field]; exists {
							t.Errorf("opt-out patch unexpectedly included %s=%v", field, patch[field])
						}
					}
				}
			})
		}
	}
}

func savedPersonaFixture(workspace string) PersonaDefinition {
	body := "Inspect the diff.\r\n"
	return PersonaDefinition{
		Workspace: workspace, ID: "reviewer", Revision: 6, Name: "Reviewer", Body: &body,
		Source: "/work/.albedo/personas/reviewer.md", Includes: []string{"../notes/review.md", "baseline.md"},
		Instructions: "Notes\n\nBaseline\n\n" + body,
	}
}

// A catalogue persona is the session's current one only when a prompt source
// keeps its ID, revision, and workspace. Two personas may share a display
// name, so the name never decides.
func TestHasPromptSourceMatchesIdentityNotName(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		ids := rapid.SampledFrom([]string{"reviewer", "other-reviewer"})
		names := rapid.SampledFrom([]string{"Careful Reviewer", "Scribe"})
		workspaces := rapid.SampledFrom([]string{"", "/work"})
		revisions := rapid.Int64Range(1, 2)
		persona := Persona{ID: ids.Draw(t, "id"), Name: names.Draw(t, "name"), Revision: revisions.Draw(t, "revision"), Workspace: workspaces.Draw(t, "workspace")}
		var sources []protocol.PromptSource
		want := false
		for range rapid.IntRange(0, 3).Draw(t, "sources") {
			id, revision, workspace := ids.Draw(t, "source id"), revisions.Draw(t, "source revision"), workspaces.Draw(t, "source workspace")
			source := protocol.PromptSource{Name: names.Draw(t, "source name"), Path: "/p.md", ID: &id, Revision: &revision}
			if workspace != "" || rapid.Bool().Draw(t, "explicit global") {
				source.Workspace = &workspace
			}
			if rapid.Bool().Draw(t, "unidentified") {
				source.ID = nil
			} else if id == persona.ID && revision == persona.Revision && workspace == persona.Workspace {
				want = true
			}
			sources = append(sources, source)
		}
		session := Session{}
		if len(sources) > 0 || rapid.Bool().Draw(t, "metadata") {
			session.Prompts = &protocol.PromptMetadata{Sources: sources}
		}
		if got := session.HasPromptSource(persona); got != want {
			t.Fatalf("HasPromptSource = %v for %+v among %+v", got, persona, sources)
		}
	})
}

// Conditional mutations must retain the observed ETag and never retry conflicts.
// A controlled peer records delivery and returns conflicts deterministically.

func TestConditionalMutationUsesObservedValidatorAndNeverRetriesConflict(t *testing.T) {
	var requests atomic.Int32
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.Method != http.MethodPatch || r.URL.String() != "/sessions/s/configuration" || r.Header.Get("If-Match") != "\"seen\"" || r.Header.Get("Content-Type") != "application/merge-patch+json" {
			t.Errorf("wrong conditional mutation: %s %s %v", r.Method, r.URL, r.Header)
		}
		w.WriteHeader(http.StatusPreconditionFailed)
		_, _ = io.WriteString(w, `{"type":"about:blank","title":"Changed","status":412,"code":"precondition_failed","detail":"Refresh first"}`)
	})
	if _, err := RenameSession(t.Context(), conn, "s", "name", ""); err == nil || requests.Load() != 0 {
		t.Fatal("unobserved mutation dispatched")
	}
	if _, err := RenameSession(t.Context(), conn, "s", "name", "\"seen\""); err == nil || requests.Load() != 1 {
		t.Fatalf("conditional conflict retried: %v count=%d", err, requests.Load())
	}
}

func TestConfigurationEditsConsumeNarrowResponseWithoutAnotherRead(t *testing.T) {
	for _, name := range []string{"rename", "effort", "window", "acp-window"} {
		t.Run(name, func(t *testing.T) {
			var requests []string
			configuration := canonicalConfig("s")
			configuration["etag"] = `"seen"`
			conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				requests = append(requests, r.Method)
				if r.URL.Path != "/sessions/s/configuration" {
					t.Errorf("unexpected resource %s", r.URL)
				}
				w.Header().Set("ETag", `"seen"`)
				if r.Method == http.MethodGet {
					_ = json.NewEncoder(w).Encode(configuration["value"])
					return
				}
				if r.Method != http.MethodPatch || r.Header.Get("If-Match") != `"seen"` {
					t.Errorf("unexpected edit %s %v", r.Method, r.Header)
				}
				configuration["etag"] = `"saved"`
				_ = json.NewEncoder(w).Encode(map[string]any{"resource": configuration, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": true}})
			})
			var saved SessionConfiguration
			var err error
			switch name {
			case "rename":
				saved, err = RenameSession(t.Context(), conn, "s", "new name", `"seen"`)
			case "effort":
				saved, err = PatchSessionEffort(t.Context(), conn, "s", "high", "")
			case "window":
				saved, err = SetContextWindow(t.Context(), conn, "s", `"seen"`, new(int64(10000)))
			case "acp-window":
				saved, err = PatchSessionContextWindow(t.Context(), conn, "s", new(10000), "")
			}
			if err != nil {
				t.Fatal(err)
			}
			want := []string{"PATCH"}
			if name == "effort" || name == "acp-window" {
				want = []string{"GET", "PATCH"}
			}
			if !slices.Equal(requests, want) || saved.ETag != `"saved"` || saved.Application == nil || !saved.Application.NeedsReload {
				t.Fatalf("requests=%v configuration=%+v", requests, saved)
			}
		})
	}
}

// liveOutputDaemon answers configuration reads and edits, holding the
// session's live_output, and ui settings reads and edits, holding the shared
// one, which a nil leaves out. It records each request as method, path and body.
func liveOutputDaemon(t *testing.T, session, shared any) (*Connection, *[]string) {
	t.Helper()
	var requests []string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		requests = append(requests, r.Method+" "+r.URL.Path+" "+string(body))
		ui := map[string]any{"thinking": true, "tools": true, "dismissed_notices": []string{}}
		if shared != nil {
			ui["live_output"] = shared
		}
		configuration := canonicalConfig("s")
		configuration["value"].(map[string]any)["live_output"] = session
		switch {
		case r.URL.Path == "/settings/ui" && r.Method == http.MethodGet:
			w.Header().Set("ETag", `"ui-a"`)
			_ = json.NewEncoder(w).Encode(ui)
		case r.URL.Path == "/settings/ui":
			var patch map[string]any
			_ = json.Unmarshal(body, &patch)
			ui["live_output"], shared = patch["live_output"], patch["live_output"]
			_ = json.NewEncoder(w).Encode(map[string]any{"group": "ui", "resource": map[string]any{"url": "/settings/ui", "etag": `"ui-b"`, "value": ui}, "application": map[string]any{"composition_changed": false, "validation": "not_applicable", "warnings": []any{}}})
		case r.Method == http.MethodGet:
			w.Header().Set("ETag", configuration["etag"].(string))
			_ = json.NewEncoder(w).Encode(configuration["value"])
		default:
			var patch map[string]any
			_ = json.Unmarshal(body, &patch)
			session = patch["live_output"]
			configuration["value"].(map[string]any)["live_output"] = session
			configuration["etag"] = `"revision-b"`
			_ = json.NewEncoder(w).Encode(map[string]any{"resource": configuration, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": false}})
		}
	})
	return conn, &requests
}

func TestSelectLiveOutputSavesTheSessionChoice(t *testing.T) {
	for _, tc := range []struct {
		choice, message string
		want            []string
	}{
		{"off", "live output: off (this session)", []string{`PATCH /sessions/s/configuration {"live_output":"off"}`}},
		{" Stream ", "live output: stream (this session)", []string{`PATCH /sessions/s/configuration {"live_output":"stream"}`}},
		{"default", "live output: stream (default)", []string{`PATCH /sessions/s/configuration {"live_output":null}`, "GET /settings/ui "}},
	} {
		t.Run(tc.choice, func(t *testing.T) {
			conn, requests := liveOutputDaemon(t, "capped", "stream")
			result, err := SelectLiveOutput(t.Context(), conn, Session{ID: "s", ETag: `"revision-a"`}, tc.choice)
			if err != nil {
				t.Fatal(err)
			}
			if !slices.Equal(*requests, tc.want) || result.Message() != tc.message || result.ETag != `"revision-b"` {
				t.Fatalf("requests=%q result=%+v message=%q", *requests, result, result.Message())
			}
		})
	}
}

func TestSelectLiveOutputRefusesAnUnknownModeWithoutARequest(t *testing.T) {
	conn, requests := liveOutputDaemon(t, nil, "capped")
	if _, err := SelectLiveOutput(t.Context(), conn, Session{ID: "s", ETag: `"revision-a"`}, "fast"); err == nil || len(*requests) != 0 {
		t.Fatalf("err=%v requests=%q", err, *requests)
	}
}

func TestReadLiveOutputNamesWhoChose(t *testing.T) {
	for _, tc := range []struct {
		name    string
		session any
		message string
		reads   int
	}{
		{"own", "off", "live output: off (this session)", 1},
		{"default", nil, "live output: capped (default)", 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			conn, requests := liveOutputDaemon(t, tc.session, "capped")
			result, err := ReadLiveOutput(t.Context(), conn, Session{ID: "s"})
			if err != nil {
				t.Fatal(err)
			}
			if result.Message() != tc.message || len(*requests) != tc.reads {
				t.Fatalf("message=%q requests=%q", result.Message(), *requests)
			}
		})
	}
}

func tierDaemon(t *testing.T, session any) (*Connection, *[]string) {
	t.Helper()
	var requests []string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		requests = append(requests, r.Method+" "+r.URL.Path+" "+string(body))
		switch r.Method {
		case http.MethodGet:
			_ = json.NewEncoder(w).Encode(map[string]any{
				"tier": session,
				"support": map[string]any{
					"status": "supported",
					"list": []any{
						map[string]any{"id": "standard", "label": "standard", "detail": nil},
						map[string]any{"id": "ultrafast", "label": "ultrafast", "detail": "fastest"},
					},
					"default": "standard",
					"source":  "the endpoint's /models list",
				},
				"message": "tier is ultrafast (choose a tier, or clear it for the default).",
			})
		default:
			var patch map[string]any
			_ = json.Unmarshal(body, &patch)
			session = patch["tier"]
			configuration := canonicalConfig("s")
			configuration["value"].(map[string]any)["tier"] = session
			configuration["etag"] = `"revision-b"`
			_ = json.NewEncoder(w).Encode(map[string]any{"resource": configuration, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": false}})
		}
	})
	return conn, &requests
}

func TestReadTierReportsWhatTheProviderOffers(t *testing.T) {
	conn, requests := tierDaemon(t, "ultrafast")
	result, err := ReadTier(t.Context(), conn, Session{ID: "s"})
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(*requests, []string{"GET /sessions/s/tier "}) || result.Session != "ultrafast" || result.Default != "standard" || result.Status != "supported" || result.Source != "the endpoint's /models list" {
		t.Fatalf("requests=%q result=%+v", *requests, result)
	}
	if len(result.Available) != 2 || !reflect.DeepEqual(result.Available[1], TierOption{ID: "ultrafast", Label: "ultrafast", Detail: new("fastest")}) {
		t.Fatalf("tiers=%+v", result.Available)
	}
}

func TestSelectTierSavesAnIdAndClearsWithDefault(t *testing.T) {
	for _, tc := range []struct {
		choice, patch string
		tier          string
	}{
		{"ultrafast", `{"tier":"ultrafast"}`, "ultrafast"},
		{" Default ", `{"tier":null}`, ""},
		{"off", `{"tier":null}`, ""},
	} {
		t.Run(tc.choice, func(t *testing.T) {
			conn, requests := tierDaemon(t, nil)
			result, err := SelectTier(t.Context(), conn, Session{ID: "s", ETag: `"revision-a"`}, tc.choice)
			if err != nil {
				t.Fatal(err)
			}
			if !slices.Equal(*requests, []string{"PATCH /sessions/s/configuration " + tc.patch}) || result.Session != tc.tier || result.ETag != `"revision-b"` || result.Message != "Tier saved." {
				t.Fatalf("requests=%q result=%+v", *requests, result)
			}
		})
	}
}

// A choice made while a turn runs is queued: the saved value stays, and what
// is queued comes back beside it, null meaning the default.
func TestChoicesQueuedDuringATurnComeBackAsPending(t *testing.T) {
	conn := controlledConnection(t, func(w http.ResponseWriter, _ *http.Request) {
		configuration := canonicalConfig("s")
		configuration["value"].(map[string]any)["tier"] = "fast"
		_ = json.NewEncoder(w).Encode(map[string]any{
			"resource":    configuration,
			"application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": false},
			"pending_switch": map[string]any{
				"model":  nil,
				"effort": map[string]any{"by": "model", "value": "high"},
				"tier":   map[string]any{"by": "user", "value": nil},
			},
		})
	})
	session := Session{ID: "s", ETag: `"revision-a"`}
	tier, err := SelectTier(t.Context(), conn, session, "default")
	if err != nil {
		t.Fatal(err)
	}
	if tier.Session != "fast" || tier.Message != "Tier changes at the next request." || tier.Pending == nil || PendingValue(*tier.Pending.Tier) != "default" || PendingValue(*tier.Pending.Effort) != "high" {
		t.Fatalf("tier=%+v pending=%+v", tier, tier.Pending)
	}
	effort, err := SelectEffort(t.Context(), conn, session, "high")
	if err != nil || effort.Message != "Effort changes at the next request." {
		t.Fatalf("effort=%+v err=%v", effort, err)
	}
}

func TestPatchUISavesTheSharedLiveOutput(t *testing.T) {
	conn, requests := liveOutputDaemon(t, nil, "capped")
	saved, err := PatchUI(t.Context(), conn, `"ui-a"`, protocol.UISettingsPatch{LiveOutput: protocol.SetPatch("off")})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{`PATCH /settings/ui {"live_output":"off"}`}
	if !slices.Equal(*requests, want) || saved.LiveOutput != "off" || saved.ETag != `"ui-b"` {
		t.Fatalf("requests=%q saved=%+v", *requests, saved)
	}
}

func TestUIPreferencesReadCappedWhileNothingChose(t *testing.T) {
	conn, _ := liveOutputDaemon(t, nil, nil)
	ui, err := GetUI(t.Context(), conn)
	if err != nil || ui.LiveOutput != DefaultLiveOutput {
		t.Fatalf("ui=%+v err=%v", ui, err)
	}
}
