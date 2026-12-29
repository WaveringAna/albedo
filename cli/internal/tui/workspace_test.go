// Fixtures the shot gallery and the benchmarks render the screens with.
package tui

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode"
	"unicode/utf8"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"pgregory.net/rapid"

	"albedo/cli/internal/attach"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/mesh"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/testutil"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"
	"albedo/cli/internal/testutil/tuishots"
	"albedo/cli/internal/tui/screens/pickers/folder"
	"albedo/cli/internal/tui/screens/pickers/folder/transfer"
	"albedo/cli/internal/tui/screens/pickers/machines"
	sessionlist "albedo/cli/internal/tui/screens/pickers/sessions"
	"albedo/cli/internal/tui/screens/settings"
	"albedo/cli/internal/tui/screens/settings/extensions"
	"albedo/cli/internal/tui/screens/settings/fields"
	"albedo/cli/internal/tui/screens/settings/integrations/discord"
)

func commandTestConnection(t *testing.T, handler http.HandlerFunc) *daemon.Connection {
	t.Helper()
	return testutil.AttachDaemon(t, handler)
}

const shotHere = "/Users/dawn/proj/albedo"

func newTestChatModel(t *testing.T, session *daemon.Session) ChatModel {
	t.Helper()
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	client := daemon.NewChatClient(conn, session.ID)
	model := NewChatModel(session, client)
	t.Cleanup(model.Close)
	return model
}

func TestTypingAFilterTokenListsAgainOnlyWhenItChangesTheFilter(t *testing.T) {
	before := fields.CurrentPreferences()
	t.Cleanup(func() { fields.SetPreferences(before) })
	fields.SetPreferences(fields.Preferences{})
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{}, nil, "/work", false, nil)
	defer app.Chat.Close()

	for _, step := range []struct {
		search, tokens string
		relist         bool
	}{
		{"", "-is:children -is:empty", false},
		{"auth", "", true},
		{"auth is:", "", false},
		{"auth is:worktree", "is:worktree", true},
		{"auth is:worktree ", "is:worktree", false},
		{"auth is:pinned", "is:pinned", true},
		{"", "-is:children -is:empty", true},
	} {
		app.SessionPicker.SearchInput.SetValue(step.search)
		if got := app.relistForFilter() != nil; got != step.relist {
			t.Errorf("search %q: relisted %v, want %v", step.search, got, step.relist)
		}
		if got := strings.Join(app.listedFilter.Tokens(), " "); got != step.tokens {
			t.Errorf("search %q: listed under %q, want %q", step.search, got, step.tokens)
		}
	}
}

func TestSearchDropsTheSavedSessionFilter(t *testing.T) {
	before := fields.CurrentPreferences()
	t.Cleanup(func() { fields.SetPreferences(before) })
	fields.SetPreferences(fields.Preferences{SessionFilter: new("-is:worktree")})
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{}, nil, "/work", false, nil)
	defer app.Chat.Close()

	for _, step := range []struct{ query, tokens string }{
		{"", "-is:worktree"},
		{"ts-sdk", ""},
		{"ts-sdk is:children", "is:children"},
		{"ts-sdk -is:worktree", "-is:worktree"},
		{"is:children", "is:children"},
		{"", "-is:worktree"},
	} {
		app.SessionPicker.SearchInput.SetValue(step.query)
		filter, _ := app.sessionFilter()
		if got := strings.Join(filter.Tokens(), " "); got != step.tokens {
			t.Errorf("query %q: listed under %q, want %q", step.query, got, step.tokens)
		}
	}
}

// Leaving the list while a transcript search waits must not lose its answer:
// the picker shows it when it opens again.
func TestTranscriptSearchFinishesAwayFromThePicker(t *testing.T) {
	before := fields.CurrentPreferences()
	t.Cleanup(func() { fields.SetPreferences(before) })
	fields.SetPreferences(fields.Preferences{})
	row := testwire.Session("found", testwire.GenerationA, 0)
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		item := maps.Clone(row)
		if r.URL.Query().Get("search") == "ttl" {
			item["search_match"] = "the cache ttl was short"
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{item}, "next": nil})
	})
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{{ID: "found", Title: "Session", Workspace: "/work"}}}, nil, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.State = AppStateSessionPicker
	app.updateSessionPickerItems()

	arrived := make(chan tea.Msg, 256)
	var start func(tea.Cmd)
	start = func(cmd tea.Cmd) {
		if cmd == nil {
			return
		}
		go func() {
			switch msg := cmd().(type) {
			case nil:
			case tea.BatchMsg:
				for _, each := range msg {
					start(each)
				}
			default:
				arrived <- msg
			}
		}()
	}
	for _, r := range "ttl" {
		_, cmd := app.Client.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
		start(cmd)
	}
	app.State = AppStateChat
	for answered := false; !answered; {
		msg := <-arrived
		_, answered = msg.(sessionlist.SearchMsg)
		_, cmd := app.Client.Update(msg)
		start(cmd)
	}
	if got := app.SessionPicker.Found["found"]; got != "the cache ttl was short" {
		t.Fatalf("the picker found %q", got)
	}
}

// The session list carries no configuration validators, so pinning,
// renaming, archiving and deleting a listed row must read the session's
// current validator before changing it, and the picker must show each change
// without being reopened. The fake daemon checks every exchange against the
// contract, so a change sent without its validator fails here.

// pickerActionsDaemon keeps each session's configuration and answers reads,
// patches and deletions the way the daemon does.
type pickerActionsDaemon struct {
	mu       sync.Mutex
	configs  map[string]map[string]any
	revision map[string]int
	deleted  []string
	requests []string
}

func (f *pickerActionsDaemon) etag(id string) string {
	return `"` + id + "-" + strings.Repeat("r", f.revision[id]+1) + `"`
}

func (f *pickerActionsDaemon) serve(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, r.Method+" "+r.URL.Path)
	id, _, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/sessions/"), "/")
	config, known := f.configs[id]
	w.Header().Set("Content-Type", "application/json")
	switch {
	case !known:
		testwire.WriteProblem(w, http.StatusNotFound, "session_not_found", id)
	case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/configuration"):
		w.Header().Set("ETag", f.etag(id))
		if err := json.NewEncoder(w).Encode(config); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
		}
	case r.Method == http.MethodGet:
		session := testwire.Session(id, testwire.GenerationA, 0)
		session["configuration_etag"] = f.etag(id)
		if err := json.NewEncoder(w).Encode(session); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
		}
	case r.Header.Get("If-Match") != f.etag(id):
		testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "stale validator")
	case r.Method == http.MethodPatch:
		var patch map[string]any
		_ = json.NewDecoder(r.Body).Decode(&patch)
		if name, ok := patch["name"]; ok {
			config["name"] = name
		}
		if preferences, ok := patch["preferences"].(map[string]any); ok {
			maps.Copy(config["preferences"].(map[string]any), preferences)
		}
		f.revision[id]++
		if err := json.NewEncoder(w).Encode(map[string]any{"resource": map[string]any{"url": "/sessions/" + id + "/configuration", "etag": f.etag(id), "value": config}, "application": map[string]any{"desired_revision": "desired-b", "loaded_revision": nil, "needs_reload": false}}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
		}
	case r.Method == http.MethodDelete:
		delete(f.configs, id)
		f.deleted = append(f.deleted, id)
		if err := json.NewEncoder(w).Encode(map[string]any{"state": "complete", "deleted_count": 1, "remaining_count": 0, "deleted_ids": []string{id}, "remaining": []any{}, "truncated": false}); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
		}
	default:
		testwire.WriteProblem(w, http.StatusMethodNotAllowed, "method_not_allowed", r.Method)
	}
}

func (f *pickerActionsDaemon) config(id string) map[string]any {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.configs[id]
}

// pickerActionsSettle runs cmd and everything it leads to, as the event loop
// would, dropping timers and anything still waiting after a second.
func pickerActionsSettle(t *testing.T, app *Workspace, cmd tea.Cmd) {
	t.Helper()
	queue := []tea.Cmd{cmd}
	for steps := 0; len(queue) > 0; steps++ {
		if steps > 256 {
			t.Fatal("the workspace never settled")
		}
		next := queue[0]
		queue = queue[1:]
		if next == nil {
			continue
		}
		if fn := runtime.FuncForPC(reflect.ValueOf(next).Pointer()); fn != nil && strings.Contains(fn.Name(), "bubbletea/v2.Tick.func") {
			continue
		}
		done := make(chan tea.Msg, 1)
		go func() { done <- next() }()
		var msg tea.Msg
		select {
		case msg = <-done:
		case <-time.After(time.Second):
			continue
		}
		switch msg := msg.(type) {
		case nil:
		case tea.BatchMsg:
			queue = append(queue, msg...)
		default:
			if reflect.TypeOf(msg).PkgPath() == "charm.land/bubbles/v2/cursor" {
				continue
			}
			_, more := app.Client.Update(msg)
			queue = append(queue, more)
		}
	}
}

func TestSessionPickerChangesListedSessionsWithoutValidators(t *testing.T) {
	before := fields.CurrentPreferences()
	t.Cleanup(func() { fields.SetPreferences(before) })
	fields.SetPreferences(fields.Preferences{})
	fake := &pickerActionsDaemon{configs: map[string]map[string]any{}, revision: map[string]int{}}
	var listed []daemon.Session
	for _, id := range []string{"pinned", "renamed", "archived"} {
		config := testwire.Configuration(id)["value"].(map[string]any)
		config["preferences"] = map[string]any{"pinned": false, "pin_order": nil, "archived": false}
		fake.configs[id] = config
		listed = append(listed, daemon.Session{ID: id, Title: id, Workspace: "/work"})
	}
	conn := commandTestConnection(t, fake.serve)
	app := NewWorkspace(conn, Bootstrap{Sessions: listed}, nil, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.Tick = func(time.Duration, func(time.Time) tea.Msg) tea.Cmd { return nil }
	_, cmd := app.Client.Update(tea.WindowSizeMsg{Width: 100, Height: 30})
	pickerActionsSettle(t, app, cmd)
	app.State = AppStateSessionPicker
	app.updateSessionPickerItems()

	pick := func(id string) {
		t.Helper()
		app.SessionPicker.Page()
		i := slices.IndexFunc(app.SessionPicker.Filtered, func(it widgets.PickerItem) bool { return it.ID == id })
		if i < 0 {
			t.Fatalf("the picker does not list %s", id)
		}
		app.SessionPicker.Cursor = i
	}
	press := func(msg tea.KeyPressMsg) {
		t.Helper()
		_, cmd := app.Client.Update(msg)
		pickerActionsSettle(t, app, cmd)
	}
	ctrl := func(code rune) { press(tea.KeyPressMsg{Code: code, Mod: tea.ModCtrl}) }
	listedSession := func(id string) (daemon.Session, bool) {
		i := slices.IndexFunc(app.Sessions, func(s daemon.Session) bool { return s.ID == id })
		if i < 0 {
			return daemon.Session{}, false
		}
		return app.Sessions[i], true
	}

	pick("pinned")
	ctrl('s')
	if pinned, ok := fake.config("pinned")["preferences"].(map[string]any)["pinned"].(bool); !ok || !pinned {
		t.Fatalf("ctrl+s did not pin the listed session: %v", fake.config("pinned")["preferences"].(map[string]any)["pinned"])
	}
	if s, _ := listedSession("pinned"); !s.Pinned {
		t.Fatal("the picker did not show the pin")
	}

	pick("renamed")
	ctrl('r')
	for _, r := range "listed-rename" {
		app.Client.Update(tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	press(tea.KeyPressMsg{Code: tea.KeyEnter})
	if name := fake.config("renamed")["name"]; name != "listed-rename" {
		t.Fatalf("ctrl+r did not rename the listed session: %v", name)
	}
	if s, _ := listedSession("renamed"); s.Title != "listed-rename" {
		t.Fatalf("the picker shows title %q", s.Title)
	}

	pick("archived")
	ctrl('a')
	if archived, ok := fake.config("archived")["preferences"].(map[string]any)["archived"].(bool); !ok || !archived {
		t.Fatalf("ctrl+a did not archive the listed session: %v", fake.config("archived")["preferences"].(map[string]any)["archived"])
	}
	if slices.ContainsFunc(app.SessionPicker.Filtered, func(it widgets.PickerItem) bool { return it.ID == "archived" }) {
		t.Fatal("the archived session is still listed")
	}

	// deletion is offered from the archive
	pick("archive")
	press(tea.KeyPressMsg{Code: tea.KeyEnter})
	pick("archived")
	ctrl('d')
	press(tea.KeyPressMsg{Code: tea.KeyEnter})
	if !slices.Contains(fake.deleted, "archived") {
		t.Fatalf("ctrl+d did not delete the archived session; requests %v", fake.requests)
	}
	if _, ok := listedSession("archived"); ok {
		t.Fatal("the picker still lists the deleted session")
	}
}

// creationReceiptFake admits session creations, drops the first
// acknowledgement, and answers receipt lookups as unavailable until released.
type creationReceiptFake struct {
	mu        sync.Mutex
	created   map[string]json.RawMessage
	dropped   bool
	available atomic.Bool
}

func (fake *creationReceiptFake) serve(w http.ResponseWriter, r *http.Request) {
	id, found := strings.CutPrefix(r.URL.Path, "/sessions/")
	if !found || strings.Contains(id, "/") {
		testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
		return
	}
	body, _ := io.ReadAll(r.Body)
	fake.mu.Lock()
	defer fake.mu.Unlock()
	stored, exists := fake.created[id]
	switch r.Method {
	case http.MethodPut:
		if exists {
			testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "the session exists")
			return
		}
		var submitted map[string]any
		_ = json.Unmarshal(body, &submitted)
		for _, key := range []string{"name", "provider_profile", "model", "effort"} {
			if _, present := submitted[key]; !present {
				submitted[key] = nil
			}
		}
		var err error
		stored, err = json.Marshal(submitted)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		fake.created[id] = stored
		if !fake.dropped {
			fake.dropped = true
			if socket, _, err := w.(http.Hijacker).Hijack(); err == nil {
				_ = socket.Close()
			}
			return
		}
		w.WriteHeader(http.StatusCreated)
	case http.MethodGet:
		if !fake.available.Load() {
			testwire.WriteProblem(w, http.StatusServiceUnavailable, "receipt_unavailable", "receipt unavailable")
			return
		}
		if !exists {
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "no such session")
			return
		}
	default:
		testwire.WriteProblem(w, http.StatusMethodNotAllowed, "method_not_allowed", "unsupported")
		return
	}
	var submitted map[string]any
	_ = json.Unmarshal(stored, &submitted)
	session := testwire.Session(id, testwire.GenerationA, 0)
	session["workspace"] = submitted["workspace"]
	session["creation"] = map[string]any{"submitted": stored, "resolved": map[string]any{"workspace": submitted["workspace"], "provider_profile": nil, "model": nil, "effort": nil}}
	w.Header().Set("ETag", `"revision-a"`)
	if err := json.NewEncoder(w).Encode(session); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
	}
}

// startScreen is the session list of a daemon with no personas.
func startScreen(t *testing.T) *Workspace {
	t.Helper()
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, _ *http.Request) {
		testwire.WriteProblem(w, http.StatusNotFound, "not_found", "no personas extension")
	})
	app := NewWorkspace(conn, Bootstrap{}, nil, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	return app
}

// startCreation chooses "new session" on the start screen and returns the
// admitted creation, before the daemon answers it.
func startCreation(t *testing.T, app *Workspace) sessionCreationPreparedMsg {
	t.Helper()
	var msg tea.Msg = widgets.PickerSelectMsg{ID: "new"}
	for range 4 {
		cmd := app.Client.Dispatch(msg)
		if cmd == nil {
			t.Fatalf("%T started nothing", msg)
		}
		msg = cmd()
		if prepared, ok := msg.(sessionCreationPreparedMsg); ok {
			app.Client.Dispatch(prepared)
			return prepared
		}
	}
	t.Fatalf("choosing a new session ended at %T", msg)
	return sessionCreationPreparedMsg{}
}

// Nothing but the user's own choice may keep a session they created from
// opening. Refreshing the list used to count as one, which left them back on
// the session list with an empty session and no message.
func TestListActivityKeepsACreatedSessionOpening(t *testing.T) {
	activity := map[string]func(*Workspace){
		"none":           func(*Workspace) {},
		"recorded open":  func(app *Workspace) { app.ApplyUI(daemon.UIPreferences{Opens: map[string]int{"other": 1}}) },
		"new listing":    func(app *Workspace) { app.loadSessionsCmd() },
		"listing landed": func(app *Workspace) { app.Client.Dispatch(sessionsLoadedMsg{Gen: app.ListingGen}) },
		"refused deletion": func(app *Workspace) {
			app.handleSessionDeletedMsg(sessionDeletedMsg{ID: "x", Result: &daemon.DeletionResult{}})
		},
		"preference change": func(app *Workspace) { app.handleSessionPreference(sessionlist.PreferenceMsg{ID: "x", Field: "pinned"}) },
	}
	for name, happen := range activity {
		t.Run(name, func(t *testing.T) {
			app := startScreen(t)
			prepared := startCreation(t, app)
			if app.State != AppStatePersonaPicker || !app.PersonaPicker.Creating() {
				t.Fatalf("state %v does not say the session is being created", app.State)
			}
			happen(app)
			app.Client.Dispatch(sessionCreatedMsg{Handle: prepared.Handle, Gen: prepared.Gen, Session: daemon.Session{ID: prepared.Handle.ID(), Workspace: "/work"}})
			if app.State != AppStateChat || app.ActiveSession == nil || app.ActiveSession.ID != prepared.Handle.ID() {
				t.Fatalf("the created session did not open: state %v, active %+v", app.State, app.ActiveSession)
			}
		})
	}
}

// A creation that fails or is left with escape returns to the start screen,
// and a failure is still on it after a listing asked for earlier lands.
func TestCreationThatDoesNotOpenReturnsWithItsReason(t *testing.T) {
	app := startScreen(t)
	app.loadSessionsCmd()
	prepared := startCreation(t, app)
	uncertain := &daemon.UncertainOutcomeError{Operation: "create session", Handle: prepared.Handle, Cause: errors.New("acknowledgement lost")}
	if app.Client.Dispatch(sessionCreatedMsg{Handle: prepared.Handle, Gen: prepared.Gen, Err: uncertain}) == nil || app.State != AppStatePersonaPicker {
		t.Fatalf("state %v stopped waiting for an uncertain creation", app.State)
	}
	app.Client.Dispatch(sessionCreatedMsg{Handle: prepared.Handle, Gen: prepared.Gen, Err: &daemon.APIError{StatusCode: http.StatusBadRequest, Code: "invalid_request"}})
	app.Client.Dispatch(sessionsLoadedMsg{Gen: app.ListingGen})
	if app.State != AppStateSessionPicker || !app.Notices.HasError() {
		t.Fatalf("a refused creation left state %v with notices %v", app.State, app.Notices)
	}

	left := startCreation(t, app)
	cancel := app.Client.Dispatch(tea.KeyPressMsg{Code: tea.KeyEscape})
	if cancel == nil {
		t.Fatal("escape did nothing while a session was being created")
	}
	app.Client.Dispatch(cancel())
	app.Client.Dispatch(sessionCreatedMsg{Handle: left.Handle, Gen: left.Gen, Session: daemon.Session{ID: left.Handle.ID(), Workspace: "/work"}})
	if app.State != AppStateSessionPicker || app.ActiveSession != nil {
		t.Fatalf("a creation the user left opened anyway: state %v", app.State)
	}
	if _, listed := app.session(left.Handle.ID()); !listed {
		t.Fatal("a creation the user left is missing from the list")
	}
}

// A creation whose outcome is uncertain is recovered after the user has
// opened another session: the created session joins the list once, and the
// user's choice stays open.
func TestUncertainCreationRecoveryKeepsTheSelectedSession(t *testing.T) {
	fake := &creationReceiptFake{created: map[string]json.RawMessage{}}
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		fake.serve(w, r)
	}))
	conn, err := daemon.Attach(t.Context(), daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	initial := &daemon.Session{ID: "initial", Workspace: "/work"}
	app := NewWorkspace(conn, Bootstrap{}, initial, initial.Workspace, false, nil)
	t.Cleanup(app.Chat.Close)
	app.Tick = func(_ time.Duration, fn func(time.Time) tea.Msg) tea.Cmd {
		return func() tea.Msg { return fn(time.Unix(1_700_000_000, 0)) }
	}

	handle, err := daemon.NewCreation(daemon.CreateSessionRequest{Workspace: "/work/new"})
	if err != nil {
		t.Fatal(err)
	}
	admit := app.Client.Dispatch(sessionCreationPreparedMsg{Conn: conn, Handle: handle, Gen: app.CreationGen})
	if admit == nil {
		t.Fatal("prepared creation was not admitted")
	}
	uncertain, ok := admit().(sessionCreatedMsg)
	if _, isUncertain := errors.AsType[*daemon.UncertainOutcomeError](uncertain.Err); !ok || !isUncertain {
		t.Fatalf("fixture did not leave the creation uncertain: %#v", uncertain)
	}

	other := daemon.Session{ID: "other", Workspace: "/work/other"}
	app.Client.Dispatch(folder.OpenSessionMsg{Session: other})
	recovery := app.Client.Dispatch(uncertain)
	if recovery == nil {
		t.Fatal("navigation discarded the uncertain creation")
	}
	fake.available.Store(true)
	resolve := app.Client.Dispatch(recovery())
	if resolve == nil {
		t.Fatal("recovery did not read the creation receipt")
	}
	app.Client.Dispatch(resolve())

	if app.ActiveSession == nil || app.ActiveSession.ID != other.ID {
		t.Fatal("recovering an older creation replaced the selected session")
	}
	listed := 0
	for _, session := range app.Sessions {
		if session.ID == handle.ID() {
			listed++
		}
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if listed != 1 || len(fake.created) != 1 {
		t.Fatalf("recovered session listed %d times, daemon holds %d", listed, len(fake.created))
	}
}

// A notice raised before any session is open follows the person into the
// session they start, and the first message they send there clears it.
func TestNoticeMovesToANewSessionAndClearsOnSend(t *testing.T) {
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{}, nil, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.AddNotice("provider selected for new sessions")
	app.setChatSession(daemon.Session{ID: "new", Workspace: "/work"}, true)
	if len(app.Chat.Notices) != 1 {
		t.Fatalf("the notice did not follow the new session: %v", app.Chat.Notices)
	}
	var cmds []tea.Cmd
	app.Chat.submitPrompt("clear the notice", &cmds)
	if len(app.Chat.Notices) != 0 {
		t.Fatalf("the notice survived the submitted turn: %v", app.Chat.Notices)
	}
}

// A queued Enter must not run an unrelated command if the screen changed
// after the user picked an action in F1.
func TestShortcutSelectionAcrossRouteChange(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		app := &Workspace{State: AppStateSessionPicker, SessionPicker: sessionlist.New("")}
		app.mount()
		client := app.Client
		client.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
		client.Update(tea.KeyPressMsg{Code: tea.KeyF1})
		for range rapid.IntRange(0, 14).Draw(t, "previous selection") {
			client.Update(tea.KeyPressMsg{Code: tea.KeyDown})
		}
		client.Update(settings.OpenMsg{})
		client.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		if !strings.Contains(client.View().Content, "shortcuts") {
			t.Fatal("Enter ran the command under the old cursor on a new screen")
		}
		client.Update(tea.KeyPressMsg{Code: tea.KeyDown})
		client.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
		if strings.Contains(client.View().Content, "shortcuts") {
			t.Fatal("could not run a newly selected command")
		}
	})
}

// A rewind keeps the open session and gives the removed message back to the
// composer, unless the person was already writing something there.
func TestRewindReloadKeepsTheSessionAndReturnsTheMessage(t *testing.T) {
	for _, draft := range []string{"", "a draft in progress"} {
		session := daemon.Session{ID: "s", Workspace: "/work"}
		app := intentOutcomeWorkspace(t, session)
		app.Chat.TextArea.SetValue(draft)
		app.handleTreeRewindReloadMsg(TreeRewindReloadMsg{Session: session, Outcome: daemon.RewindOutcome{ArchiveSessionID: "archive-id", Input: "rewind second turn", HasInput: true}})
		if app.ActiveSession == nil || app.ActiveSession.ID != "s" || app.State != AppStateChat {
			t.Fatalf("the rewind left the session: %+v", app.ActiveSession)
		}
		want := draft
		if want == "" {
			want = "rewind second turn"
		}
		if got := app.Chat.TextArea.Value(); got != want {
			t.Fatalf("draft %q: composer holds %q, want %q", draft, got, want)
		}
	}
}

func TestTerminalPrefsSaveFromConfigAndApplyLive(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	before := fields.CurrentPreferences()
	t.Cleanup(func() { fields.SetPreferences(before) })
	path := filepath.Join(home, "tui.json")
	if err := os.WriteFile(path, []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	p := fields.CurrentPreferences()
	p.Names = fields.NamesPretty
	fields.SetPreferences(p)
	fields.LoadPrefs()
	if fields.CurrentPreferences().Names != fields.NamesIDs {
		t.Fatal("a damaged tui.json must fall back to the defaults")
	}
	if err := os.WriteFile(path, []byte(`{"theme":"dusk"}`), 0o600); err != nil {
		t.Fatal(err)
	}

	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	chat := NewChatModel(&daemon.Session{ID: "session", Provider: "work", Model: "gpt-5", Effort: "xhigh"}, daemon.NewChatClient(conn, "session"))
	defer chat.Close()
	chat, _ = chat.Update(chatModelNameMsg{SessionID: chat.SessionID, Generation: chat.Generation, Profile: chat.Provider, Model: chat.Model, Label: "GPT-5"})
	if header := chat.header(120); !strings.Contains(header, "gpt-5:xhigh") {
		t.Fatalf("ids are the default: %q", header)
	}

	page := fields.New(nil)
	page.SetSize(120, 30)
	page, _ = page.Update(fields.LoadedMsg{Gen: page.Generation, Settings: daemon.ExtensionSettings{ETag: `"settings-a"`}})
	for range 64 {
		if row, _ := page.HighlightedListRow(); row.Key == "tui.json/display\nmodel names" {
			break
		}
		page, _ = page.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	}
	for _, want := range []string{"gpt-5 · extra high", "GPT-5 · Extra high"} {
		var cmd tea.Cmd
		page, cmd = page.Update(tea.KeyPressMsg{Code: tea.KeyRight})
		page, _ = page.Update(cmd())

		if data := testutil.ReadFile(t, path); !strings.Contains(string(data), `"theme": "dusk"`) {
			t.Fatalf("tui.json after the pick: %s", data)
		}
		if header := chat.header(120); !strings.Contains(header, want) {
			t.Fatalf("the open chat after the pick: %q, want %q", header, want)
		}
	}
	fields.SetPreferences(fields.Preferences{})
	fields.LoadPrefs()
	if fields.CurrentPreferences().Names != fields.NamesPretty {
		t.Fatalf("tui.json did not read back as names: %v", fields.CurrentPreferences().Names)
	}

	page, cmd := page.Update(tea.KeyPressMsg{Code: tea.KeyRight})
	page, _ = page.Update(cmd())

	if data := testutil.ReadFile(t, path); strings.Contains(string(data), "modelNames") || !strings.Contains(string(data), "dusk") || fields.CurrentPreferences().Names != fields.NamesIDs {
		t.Fatalf("picking ids again must drop the key and keep the rest: %s", data)
	}
	if !strings.Contains(page.Page().Render(120, 30, pageTheme()), "claude-opus-5-5") {
		t.Fatal("the row shows the default again")
	}
}

// /quota reads the daemon's /usage/quota answer. A daemon with no accounts to
// poll answers no readings, which the screen must take as settled rather than
// a failure, and esc must return to the chat.
func TestQuotaOpensOnADaemonWithoutReadingsAndLeaves(t *testing.T) {
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/usage/quota" {
			_, _ = w.Write([]byte(`{"items":[]}`))
			return
		}
		testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
	})
	session := daemon.Session{ID: "s", Workspace: "/work"}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.Tick = func(time.Duration, func(time.Time) tea.Msg) tea.Cmd { return nil }
	app.State = AppStateChat
	app.Client.Update(tea.WindowSizeMsg{Width: 120, Height: 30})

	_, cmd := app.Client.Update(ChatExecuteCommandMsg{Name: "/quota"})
	pickerActionsSettle(t, app, cmd)
	if app.State != AppStateQuota {
		t.Fatalf("/quota opened state %v", app.State)
	}
	if app.Quota.Loading || app.Quota.Error != "" || !strings.Contains(ansi.Strip(app.Client.View().Content), "No quota readings yet") {
		t.Fatalf("the read did not settle on no readings: loading %v, error %q", app.Quota.Loading, app.Quota.Error)
	}
	_, cmd = app.Client.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	pickerActionsSettle(t, app, cmd)
	if app.State != AppStateChat {
		t.Fatalf("esc left state %v", app.State)
	}
}

// A subpage opened by the extensions picker used to send Esc straight to chat.
func TestSettingsKeepsPickerWhenReturningFromNestedDiscord(t *testing.T) {
	m := Workspace{State: AppStateChat, ActiveSession: &daemon.Session{ID: "session"}, Width: 100, Height: 24}
	m.Receive(settings.OpenMsg{})
	for _, key := range tuishots.TypedKeys("extensions") {
		m.Settings, _ = m.Settings.Update(key)
	}
	m.Receive(settings.ManageExtensions)
	m.Receive(discord.OpenMsg{})
	m.Receive(discord.DoneMsg{})
	if m.State != AppStateExtensionPicker {
		t.Fatal("leaving Discord skipped the extensions picker")
	}
	m.Receive(extensions.ExtensionPickerDoneMsg{})
	if m.State != AppStateSettings || m.Settings.FilterText() != "extensions" {
		t.Fatal("leaving extensions lost the settings search")
	}
	m.Receive(settings.CloseMsg{})
	if m.State != AppStateChat {
		t.Fatal("exiting settings did not return to chat")
	}
}

func TestDiscordManagerReturnsToDeclaredFields(t *testing.T) {
	m := Workspace{State: AppStateChat, ActiveSession: &daemon.Session{ID: "session"}, Width: 100, Height: 24}
	m.Receive(settings.OpenMsg{})
	declared := daemon.ExtensionSettings{Sections: []daemon.ExtensionSettingsSection{
		{Name: "discord", Label: "Discord", Fields: []daemon.ExtensionSetting{
			{Key: "debounceMs", Label: "message debounce (ms)", Kind: daemon.SettingInteger},
		}},
	}}
	m.Settings.SetInventory([]daemon.GlobalExtension{{ID: "discord", Enabled: true}}, declared.Sections, daemon.SignIns{}, true)
	m.Receive(settings.ManageExtensions)
	m.ExtensionPicker, _ = m.ExtensionPicker.Update(extensions.PickerLoadedMsg{
		Gen:        m.ExtensionPicker.Generation,
		Extensions: []extensions.ExtensionItem{{Name: "discord", Shelf: "channels", Enabled: true}},
	})
	key := tea.KeyPressMsg{Code: 'w', Mod: tea.ModCtrl}
	_, shortcut := m.ExtensionPicker.Update(key)
	if shortcut == nil {
		t.Fatal("manage extensions has no settings action for Discord")
	}
	m.Receive(shortcut())
	if m.State != AppStateConfigPage {
		t.Fatal("Discord opened its manager before showing its fields")
	}
	m.ConfigPage, _ = m.ConfigPage.Update(fields.LoadedMsg{Gen: m.ConfigPage.Generation, Settings: declared})
	var cmd tea.Cmd
	m.ConfigPage, cmd = m.ConfigPage.Update(tea.KeyPressMsg{Code: tea.KeyEnter})
	if cmd == nil {
		t.Fatal("missing Discord management action")
	}
	m.Receive(cmd())
	if m.State != AppStateDiscordPage {
		t.Fatal("the management action did not open Discord")
	}
	m.Receive(discord.DoneMsg{})
	m.ConfigPage, _ = m.ConfigPage.Update(tea.KeyPressMsg{Code: tea.KeyDown})
	row, ok := m.ConfigPage.HighlightedListRow()
	if m.State != AppStateConfigPage || !ok || row.Key != "discord/debounceMs" {
		t.Fatal("leaving Discord did not return to its declared fields")
	}
}

// These unit tests read Bubble Tea's title metadata, which the daemon E2E
// tests cannot see: terminal capture holds only the rendered body.

func TestWindowTitleTracksActiveSession(t *testing.T) {
	t.Setenv("ALBEDO_WINDOW_TITLE", "id")
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	first := daemon.Session{ID: "01901234-1234-5678-9012-123456789012", Title: "First"}
	second := daemon.Session{ID: "01901234-1234-5678-9012-123456789013", Title: "Second"}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{first, second}}, &first, "", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	assertTitle := func(name, id string) {
		t.Helper()
		if got, want := app.Client.View().WindowTitle, name+" — albedo ["+id+"]"; got != want {
			t.Fatalf("title = %q, want %q", got, want)
		}
	}
	assertTitle("First", first.ID)
	first.Title = "Renamed"
	app.Client.Update(chrome.SessionRenamedMsg{Configuration: daemon.SessionConfiguration{Value: protocol.SessionConfiguration{ID: first.ID, Name: &first.Title}}})
	assertTitle("Renamed", first.ID)
	// Renaming another session must not retitle this window.
	second.Title = "Other renamed"
	app.Client.Update(chrome.SessionRenamedMsg{Configuration: daemon.SessionConfiguration{Value: protocol.SessionConfiguration{ID: second.ID, Name: &second.Title}}})
	assertTitle("Renamed", first.ID)
	app.State = AppStateSessionPicker
	app.Client.Update(widgets.PickerSelectMsg{ID: second.ID})
	assertTitle("Other renamed", second.ID)
	snapshot := second
	snapshot.Title = "Snapshot name"
	app.Client.Update(ChatStreamEventMsg{
		SessionID: second.ID, Generation: app.Chat.Generation,
		Event: daemon.StreamEvent{Type: daemon.EventReset, Snapshot: &snapshot},
	})
	assertTitle("Snapshot name", second.ID)
	// A reset from an old stream must not rename the newly selected session.
	app.Client.Update(ChatStreamEventMsg{
		SessionID: first.ID, Generation: app.Chat.Generation,
		Event: daemon.StreamEvent{Type: daemon.EventReset, Snapshot: &first},
	})
	assertTitle("Snapshot name", second.ID)
	snapshot.Title = "Listing name"
	app.Client.Update(sessionsLoadedMsg{Gen: app.ListingGen, Sessions: []daemon.Session{snapshot}})
	assertTitle("Listing name", second.ID)
}

// A terminal decides from the reported state whether to call someone over, so
// each step of a session's life must reach it as the protocol means it.
func TestProgramStatusFollowsTheSession(t *testing.T) {
	t.Setenv("ALBEDO_WINDOW_TITLE", "")
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := daemon.Session{ID: "01901234-1234-5678-9012-123456789012", Title: "Fix\nlogin"}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, "", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	stream := func(event daemon.StreamEvent) {
		app.Client.Update(ChatStreamEventMsg{SessionID: session.ID, Generation: app.Chat.Generation, Event: event})
	}
	running := func(running bool) {
		stream(daemon.StreamEvent{Type: "status", Status: &daemon.AgentStatus{Running: running, Idle: !running}})
	}
	finish := func(outcome daemon.TurnOutcome) {
		running(true)
		stream(daemon.StreamEvent{Type: daemon.EventTurnCompleted, Outcome: outcome})
		running(false)
	}
	want := func(step string, state tea.ProgramState, kind tea.ProgramStatusKind, message string) {
		t.Helper()
		got := app.Client.View().ProgramStatus
		if got == nil || *got != (tea.ProgramStatus{App: "albedo", State: state, Kind: kind, Message: message}) {
			t.Fatalf("%s: status = %+v, want %s %s %q", step, got, state, kind, message)
		}
	}

	if got := app.Client.View().ProgramStatus; got != nil {
		t.Fatalf("status before the daemon answered = %+v", got)
	}
	running(false)
	want("opened", tea.ProgramStateIdle, "", "")
	running(true)
	want("turn started", tea.ProgramStateWorking, "", "")
	finish(daemon.OutcomeCompleted)
	want("finished in view", tea.ProgramStateIdle, "", "")

	app.Client.Update(tea.BlurMsg{})
	finish(daemon.OutcomeInterrupted)
	want("interrupted", tea.ProgramStateIdle, "", "")
	finish(daemon.OutcomeCompleted)
	want("finished out of view", tea.ProgramStateDone, "", "")
	app.Client.Update(tea.FocusMsg{})
	want("looked at", tea.ProgramStateIdle, "", "")
	finish(daemon.OutcomeFailed)
	want("failed", tea.ProgramStateError, "", "")

	offer := daemon.QuestionSet{ID: "offer", Status: "open", Questions: []daemon.QuestionItem{{ID: "q", Question: "Start one?", Options: []daemon.QuestionOption{{Label: "Tidy", Start: &daemon.SuggestedStart{}}}}}}
	app.Chat.questions.Loaded([]daemon.QuestionSet{offer}, 0, nil, false, false)
	want("sessions suggested", tea.ProgramStateError, "", "")
	set := sampleQuestionSet(true)
	app.Chat.questions.Loaded([]daemon.QuestionSet{offer, set}, 0, nil, false, false)
	running(true)
	want("asked during a turn", tea.ProgramStateWorking, "", "")
	running(false)
	want("waiting for an answer", tea.ProgramStateBlocked, tea.ProgramStatusKindQuestion, "")
	app.titleMode = titleName
	want("titles on", tea.ProgramStateBlocked, tea.ProgramStatusKindQuestion, set.Questions[0].Question)
	running(true)
	want("titles on, working", tea.ProgramStateWorking, "", "Fix login")
}

// TestWindowTitleSanitizesUntrustedNames generates session names from printable
// text mixed with C0 and C1 controls, escape sequences, bidi overrides, line
// separators, and wide runes. The title goes into an OSC payload, so it must
// never carry a control or format rune, and the session ID at its end is never
// cut while the name is capped.
func TestWindowTitleSanitizesUntrustedNames(t *testing.T) {
	pieces := []string{"a", "Rose", " ", "café", "界", "🌹", "\x00", "\x07", "\t", "\n", "\r", "\x1b", "\x1b[31m", "\x1b]2;injected\x07", "\x1b\\", "\u009b", "\u009c", "\u0085", "\u202e", "\u2066", "\u200b", "\u2028", "\ufeff", "\x7f"}
	property.Check(t, func(t *rapid.T) {
		var name strings.Builder
		for _, piece := range rapid.SliceOfN(rapid.SampledFrom(pieces), 0, 160).Draw(t, "name") {
			name.WriteString(piece)
		}
		got := windowTitle(titleWithID, &daemon.Session{ID: "full-session-id", Title: name.String()})
		shown, ok := strings.CutSuffix(got, "albedo [full-session-id]")
		if !ok {
			t.Fatalf("title %q lost its suffix", got)
		}
		if shown != "" {
			shown, ok = strings.CutSuffix(shown, " — ")
			if !ok || shown == "" {
				t.Fatalf("title %q has no name before the suffix", got)
			}
		}
		if count := utf8.RuneCountInString(shown); count > windowTitleNameLimit {
			t.Fatalf("name of %d runes in %q", count, got)
		}
		for _, r := range got {
			if r < 0x20 || (r >= 0x7f && r <= 0x9f) || unicode.Is(unicode.Cf, r) || r == '\u2028' || r == '\u2029' {
				t.Fatalf("title %q carries %U", got, r)
			}
		}
	})
}

// A name of wide runes is cut by runes, not bytes or cells.
func TestWindowTitleCutsANameByRunes(t *testing.T) {
	got := windowTitle(titleWithID, &daemon.Session{ID: "full-session-id", Title: "\x1b[31m" + strings.Repeat("界", 200)})
	if want := strings.Repeat("界", 120) + " — albedo [full-session-id]"; got != want {
		t.Fatalf("title = %q, want %q", got, want)
	}
}

// The /cd question's keys and the move it drives against a fake daemon. The
// e2e suite has no second host to move to; these pin what the box does with
// each key, that the highlight follows the preflight only until a key moves
// it, and that a target that never answers ends in the banner, not a hang.

var (
	keyEnter = tea.KeyPressMsg{Code: tea.KeyEnter}
	keyEsc   = tea.KeyPressMsg{Code: tea.KeyEscape}
	keyDown  = tea.KeyPressMsg{Code: tea.KeyDown}
	keyUp    = tea.KeyPressMsg{Code: tea.KeyUp}
)

func TestCDTypedLocalFolderAsksNothing(t *testing.T) {
	if _, remote := cdTarget(shotHere, "../other"); remote {
		t.Fatal("a local folder asked the question")
	}
	if target, remote := cdTarget(shotHere, "vassago:fleet"); !remote || target != "vassago:~/fleet" {
		t.Fatalf("target = %q, %v", target, remote)
	}
}

// moveBody is what a move's POST asked for.
type moveBody struct {
	Profiles   map[string]string `json:"profiles"`
	Target     string            `json:"target"`
	TransferID string            `json:"transfer_id"`
}

// moveDaemon is a fake source daemon that can move a session; preflight is
// its answer, an available move of one session when empty, and polled the
// move as a read finds it, active when empty.
type moveDaemon struct {
	preflight string
	polled    string
	moves     []moveBody
	mu        sync.Mutex
	polls     int
}

func (d *moveDaemon) serve(t *testing.T) *daemon.Connection {
	t.Helper()
	return commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		d.mu.Lock()
		defer d.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/transfers/preflight":
			if r.URL.Query().Get("target") != cdShotTarget || r.URL.Query().Get("session_id") != "a" {
				t.Errorf("preflight asked %s", r.URL.RawQuery)
			}
			_, _ = io.WriteString(w, cmp.Or(d.preflight, `{"available":true,"reason":null,"target_daemon":{"host":"vassago","protocol":1,"home":"/home/ana/.albedo"},"sessions":["a"],"runs_there":[]}`))
		case r.Method == http.MethodPost && r.URL.Path == "/sessions/a/move":
			var body moveBody
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Errorf("move body: %v", err)
			}
			d.moves = append(d.moves, body)
			w.WriteHeader(http.StatusAccepted)
			_, _ = io.WriteString(w, `{"id":"`+body.TransferID+`","session_id":"a","target":"`+cdShotTarget+`","state":"copying","progress":{"bytes_done":10,"bytes_total":1024},"error":null,"reason":null,"target_session_id":null,"target_home":null,"lost":[],"bindings":[]}`)
		case strings.HasPrefix(r.URL.Path, "/transfers/"):
			d.polls++
			_, _ = io.WriteString(w, cmp.Or(d.polled, `{"id":"x","session_id":"a","target":"`+cdShotTarget+`","state":"active","progress":{"bytes_done":1024,"bytes_total":1024},"error":null,"reason":null,"target_session_id":"a","target_home":"/home/ana/.albedo","lost":["python namespace"],"bindings":[]}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})
}

// settleCD runs cmd and feeds what it returns back into app until nothing is
// left but ticks, which it drops.
func settleCD(t *testing.T, app *Workspace, cmd tea.Cmd) {
	t.Helper()
	queue := []tea.Cmd{cmd}
	for len(queue) > 0 {
		next := queue[0]
		queue = queue[1:]
		if next == nil {
			continue
		}
		done := make(chan tea.Msg, 1)
		go func() { done <- next() }()
		var msg tea.Msg
		select {
		case msg = <-done:
		case <-time.After(30 * time.Second):
			t.Fatal("a command did not return")
		}
		switch msg := msg.(type) {
		case tea.BatchMsg:
			queue = append(queue, msg...)
			continue
		case transfer.AnimationTick, nil:
			continue
		}
		_, more := app.Client.Update(msg)
		queue = append(queue, more)
	}
}

func TestCDYesMovesThenShowsAnUnreachableTargetInTheBanner(t *testing.T) {
	fake := &moveDaemon{}
	session := cdShotSession()
	app := NewWorkspace(fake.serve(t), Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	defer app.Chat.Close()
	var opened []string
	app.openAttachment = func(_ context.Context, host, home string) (*attach.Attachment, error) {
		opened = append(opened, host+" "+home)
		return nil, errors.New("connection refused")
	}
	app.Client.Update(tea.WindowSizeMsg{Width: 120, Height: 30})
	_, cmd := app.Client.Update(ChatExecuteCommandMsg{Name: "/cd", Args: cdShotTarget})
	settleCD(t, app, cmd)
	if app.cd == nil || !strings.Contains(ansi.Strip(strings.Join(app.cd.View(120, 40), "\n")), "› yes") {
		t.Fatal("the question did not open on yes for an available target")
	}
	_, cmd = app.Client.Update(keyEnter)
	settleCD(t, app, cmd)
	if len(fake.moves) != 1 || fake.moves[0].Target != cdShotTarget || fake.moves[0].TransferID == "" || fake.moves[0].Profiles != nil {
		t.Fatalf("moves = %v", fake.moves)
	}
	if len(opened) != 1 || opened[0] != "vassago /home/ana/.albedo" {
		t.Fatalf("attached to %q", opened)
	}
	if app.cd != nil || app.ActiveSession.Moved == nil || !app.Chat.movedFailed {
		t.Fatal("a failed attach must close the box and leave the moved banner with its error")
	}
	banner := strings.Join(app.Chat.movedRows(120), "\n")
	for _, want := range []string{"moved to vassago", "/home/ana/.albedo", "connection refused"} {
		if !strings.Contains(banner, want) {
			t.Fatalf("banner lacks %q:\n%s", want, banner)
		}
	}
}

func TestCDYesSendsTheProfilesPicked(t *testing.T) {
	fake := &moveDaemon{preflight: `{"available":true,"reason":null,"target_daemon":{"host":"vassago","protocol":1,"home":"/home/ana/.albedo"},"sessions":["a","b"],"runs_there":[` +
		`{"session_id":"a","name":"fleet rollout","ok":false,"profile":"claude","model":"claude-opus-5-5","reason":"vassago has no claude profile","alternatives":["bedrock","vertex"]},` +
		`{"session_id":"b","name":"scout","ok":true,"profile":"codex","model":"gpt-5.6-luna","reason":null,"alternatives":[]}]}`}
	session := cdShotSession()
	app := NewWorkspace(fake.serve(t), Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	defer app.Chat.Close()
	app.openAttachment = func(context.Context, string, string) (*attach.Attachment, error) {
		return nil, errors.New("connection refused")
	}
	app.Client.Update(tea.WindowSizeMsg{Width: 120, Height: 30})
	_, cmd := app.Client.Update(ChatExecuteCommandMsg{Name: "/cd", Args: cdShotTarget})
	settleCD(t, app, cmd)
	for _, key := range []tea.KeyPressMsg{keyDown, keyDown, keyEnter, keyUp, keyUp} {
		app.Client.Update(key)
	}
	_, cmd = app.Client.Update(keyEnter)
	settleCD(t, app, cmd)
	if len(fake.moves) != 1 || len(fake.moves[0].Profiles) != 1 || fake.moves[0].Profiles["a"] != "vertex" {
		t.Fatalf("moves = %+v", fake.moves)
	}
}

// An older target is refused in the preflight and, should a move start
// anyway, at its staging. Both read the code as a target to update and keep
// the target's words, which name what it lacks, beneath.
func TestCDAnOlderTargetSaysToUpdateItAndKeepsItsWords(t *testing.T) {
	const lacks = "core/sessions here lacks pending_switch_caller, pending_switch_model"
	boxed := func(app *Workspace) string {
		box := strings.ReplaceAll(ansi.Strip(strings.Join(app.cd.View(120, 40), "\n")), "│", "")
		return strings.Join(strings.Fields(box), " ")
	}
	open := func(fake *moveDaemon) *Workspace {
		session := cdShotSession()
		app := NewWorkspace(fake.serve(t), Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
		t.Cleanup(app.Chat.Close)
		app.Client.Update(tea.WindowSizeMsg{Width: 120, Height: 40})
		_, cmd := app.Client.Update(ChatExecuteCommandMsg{Name: "/cd", Args: cdShotTarget})
		settleCD(t, app, cmd)
		return app
	}
	says := func(box string) {
		t.Helper()
		for _, want := range []string{"older than this one", "Update albedo on vassago.", lacks} {
			if !strings.Contains(box, want) {
				t.Fatalf("the box lacks %q:\n%s", want, box)
			}
		}
	}

	before := open(&moveDaemon{preflight: `{"available":false,"reason":"` + lacks + `","code":"transfer_target_older","target_daemon":{"host":"vassago","protocol":1,"home":"/home/ana/.albedo"},"sessions":["a"],"runs_there":[]}`})
	_, action, _ := before.cd.Handle(before.Conn, keyEnter)
	if _, ok := action.(transfer.KernelMove); !ok {
		t.Fatal("an older target must offer only no")
	}
	says(boxed(before))

	fake := &moveDaemon{polled: `{"id":"x","session_id":"a","target":"` + cdShotTarget + `","state":"failed","progress":{"bytes_done":0,"bytes_total":0},"error":{"code":"transfer_target_older","detail":"` + lacks + `"},"reason":null,"target_session_id":null,"target_home":null,"lost":[],"bindings":[]}`}
	during := open(fake)
	_, cmd := during.Client.Update(keyEnter)
	settleCD(t, during, cmd)
	if during.cd == nil || !during.cd.Visible() {
		t.Fatal("a move refused at staging must fail in the box")
	}
	says(boxed(during))
}

// An extension that failed to load on the target is no reason to update
// albedo there, and a staging refusal from a target that can't tell that
// apart from an older build names both causes. Both keep the target's words.

func TestCDNoMovesOnlyTheKernel(t *testing.T) {
	fake := &moveDaemon{}
	session := cdShotSession()
	app := NewWorkspace(fake.serve(t), Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	defer app.Chat.Close()
	settleCD(t, app, app.askCD(cdShotTarget, nil))
	app.Client.Update(keyDown)
	_, cmd := app.Client.Update(keyEnter)
	if app.cd != nil || cmd == nil {
		t.Fatal("no must close the box and move the session's folder")
	}
	if _, ok := cmd().(folder.MovedMsg); !ok {
		t.Fatal("no did not move the folder")
	}
	if len(fake.moves) != 0 {
		t.Fatal("no moved the session to the other daemon")
	}
}

func TestQuittingTheAttachedViewReturnsToTheSessionList(t *testing.T) {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := cdShotSession()
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	child := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	child.nested = true
	app.attachedTo = &attachedApp{app: child, attachment: &attach.Attachment{}}
	_, cmd := app.Client.Update(ChatQuitMsg{})
	msg := cmd()
	if _, ok := msg.(detachMsg); !ok {
		t.Fatalf("the attached view quit the program: %T", msg)
	}
	app.Client.Update(msg)
	if app.attachedTo != nil || app.State != AppStateSessionPicker {
		t.Fatal("detaching must return to this daemon's session list")
	}
}

// The /cd checklist's keys and the finish it drives against a fake daemon.
// The e2e suite has no second host to move to; these pin that the checklist
// is one choice, all or later, that later leaves the move resumable from the
// chat and from /cd, that a partial failure keeps the box with each
// binding's status to retry, and that a long checklist fits the screen.

// The target's notes, such as a webhook to give a secret there, are on the
// checklist before finishing, whether or not anything here is disarmed.

// checklistDaemon is a fake source daemon whose move reaches its checklist;
// finishes answers each finish in turn.
type checklistDaemon struct {
	finishes []string
	reads    int
	mu       sync.Mutex
}

func checklistMove(state string, statuses ...string) string {
	var bindings []string
	for i, status := range statuses {
		bindings = append(bindings, fmt.Sprintf(`{"kind":"schedule","id":"s%d","label":"job %d","detail":"every 1h","old_url":null,"new_url":null,"status":%q,"error":null}`, i, i, status))
	}
	errText := "null"
	if slices.Contains(statuses, "failed") {
		errText = `{"code":"disarm_failed","detail":"1 could not be disarmed"}`
	}
	return `{"id":"t1","session_id":"a","target":"` + cdShotTarget + `","state":"` + state + `","progress":{"bytes_done":1,"bytes_total":1},"error":` + errText + `,"reason":null,"target_session_id":"a","target_home":"/home/ana/.albedo","lost":[],"bindings":[` + strings.Join(bindings, ",") + `]}`
}

func (d *checklistDaemon) serve(t *testing.T) *daemon.Connection {
	t.Helper()
	return commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		d.mu.Lock()
		defer d.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/transfers/t1/finish":
			if len(d.finishes) == 0 {
				t.Error("finished more often than scripted")
				w.WriteHeader(http.StatusConflict)
				return
			}
			_, _ = io.WriteString(w, d.finishes[0])
			d.finishes = d.finishes[1:]
		case r.Method == http.MethodGet && r.URL.Path == "/transfers/t1":
			d.reads++
			_, _ = io.WriteString(w, checklistMove("checklist", "pending"))
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})
}

// pendingApp is a chat on session a, its move to vassago waiting in its
// checklist.
func pendingApp(t *testing.T, conn *daemon.Connection) *Workspace {
	t.Helper()
	session := cdShotSession()
	session.MovePending = &daemon.SessionMovePending{TransferID: "t1", Host: "vassago"}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.Client.Update(tea.WindowSizeMsg{Width: 120, Height: 30})
	return app
}

func TestCDChecklistLaterLeavesTheMoveToResumeFromTheChatAndCD(t *testing.T) {
	fake := &checklistDaemon{}
	app := pendingApp(t, fake.serve(t))
	if !strings.Contains(strings.Join(app.Chat.movedRows(120), "\n"), "moving to vassago · checklist pending") {
		t.Fatal("the chat does not say its move waits")
	}
	_, cmd := app.Client.Update(keyEnter)
	settleCD(t, app, cmd)
	if !app.cd.Visible() || fake.reads != 1 {
		t.Fatal("enter on an empty composer must reopen the checklist, read afresh")
	}
	if !strings.Contains(ansi.Strip(strings.Join(app.cd.View(120, 30), "\n")), cdShotTarget) {
		t.Fatalf("the reopened box names %q", ansi.Strip(strings.Join(app.cd.View(120, 30), "\n")))
	}
	app.Client.Update(keyEsc)
	if app.cd != nil || app.ActiveSession.MovePending == nil || app.Chat.movePending == nil {
		t.Fatal("later must close the box and leave the move pending")
	}
	_, cmd = app.Client.Update(ChatExecuteCommandMsg{Name: "/cd", Args: "elsewhere"})
	settleCD(t, app, cmd)
	if !app.cd.Visible() || fake.reads != 2 {
		t.Fatal("/cd on a session whose move waits must reopen its checklist")
	}
}

func TestCDChecklistRetriesAPartialFinishThenOpensTheSessionThere(t *testing.T) {
	fake := &checklistDaemon{finishes: []string{
		checklistMove("checklist", "disarmed", "failed"),
		checklistMove("active", "disarmed", "disarmed"),
	}}
	app := pendingApp(t, fake.serve(t))
	var opened []string
	app.openAttachment = func(_ context.Context, host, home string) (*attach.Attachment, error) {
		opened = append(opened, host+" "+home)
		return nil, errors.New("connection refused")
	}
	_, cmd := app.Client.Update(keyEnter)
	settleCD(t, app, cmd)
	_, cmd = app.Client.Update(keyEnter)
	settleCD(t, app, cmd)
	if !app.cd.Visible() {
		t.Fatal("a partial finish must keep the checklist")
	}
	box := ansi.Strip(strings.Join(app.cd.View(120, 30), "\n"))
	for _, want := range []string{"✓ schedule", "✗ schedule", "1 could not be disarmed", "retry"} {
		if !strings.Contains(box, want) {
			t.Fatalf("box lacks %q:\n%s", want, box)
		}
	}
	_, cmd = app.Client.Update(keyEnter)
	settleCD(t, app, cmd)
	if len(fake.finishes) != 0 || len(opened) != 1 || opened[0] != "vassago /home/ana/.albedo" {
		t.Fatalf("finishes left %d, attached to %q", len(fake.finishes), opened)
	}
	if app.cd != nil || app.ActiveSession.Moved == nil || app.ActiveSession.MovePending != nil {
		t.Fatal("a finished move marks the session moved and no longer pending")
	}
}

// /live-output reads and saves the session's own choice under the validator
// the last save returned, and names the shared mode while the session follows it.
func TestLiveOutputCommandSavesTheSessionChoice(t *testing.T) {
	var live any
	var bodies []string
	revision := 1
	etag := func() string { return `"revision-` + strconv.Itoa(revision) + `"` }
	conn := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		configuration := testwire.Configuration("s")
		value := configuration["value"].(map[string]any)
		switch {
		case r.URL.Path == "/settings/ui":
			w.Header().Set("ETag", `"ui-a"`)
			_ = json.NewEncoder(w).Encode(map[string]any{"thinking": true, "tools": true, "dismissed_notices": []string{}, "live_output": "capped"})
		case r.Method == http.MethodGet:
			value["live_output"] = live
			w.Header().Set("ETag", etag())
			_ = json.NewEncoder(w).Encode(value)
		case r.Header.Get("If-Match") != etag():
			testwire.WriteProblem(w, http.StatusPreconditionFailed, "precondition_failed", "stale")
		default:
			body, _ := io.ReadAll(r.Body)
			bodies = append(bodies, string(body))
			var patch map[string]any
			_ = json.Unmarshal(body, &patch)
			live, value["live_output"] = patch["live_output"], patch["live_output"]
			revision++
			configuration["etag"] = etag()
			_ = json.NewEncoder(w).Encode(map[string]any{"resource": configuration, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": false}})
		}
	})
	session := daemon.Session{ID: "s", Workspace: "/work", ETag: etag()}
	app := NewWorkspace(conn, Bootstrap{Sessions: []daemon.Session{session}}, &session, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	for _, step := range []struct{ args, message string }{
		{"off", "live output: off (this session)"},
		{"", "live output: off (this session)"},
		{"stream", "live output: stream (this session)"},
		{"default", "live output: capped (default)"},
		{"", "live output: capped (default)"},
	} {
		app.CommandGen++
		msg, ok := app.executeCommandCmd("/live-output", step.args, app.CommandGen)().(commandExecutedMsg)
		if !ok || msg.Err != nil || msg.Message != step.message {
			t.Fatalf("/live-output %s: %+v", step.args, msg)
		}
		app.handleCommandExecutedMsg(msg)
		if app.ActiveSession.ETag != etag() {
			t.Fatalf("/live-output %s left validator %s, daemon holds %s", step.args, app.ActiveSession.ETag, etag())
		}
	}
	if want := []string{`{"live_output":"off"}`, `{"live_output":"stream"}`, `{"live_output":null}`}; !slices.Equal(bodies, want) {
		t.Fatalf("patches %q, want %q", bodies, want)
	}
}

// The default choice in the /live-output menu names the shared mode the
// daemon last acknowledged.
func TestLiveOutputMenuNamesTheSharedMode(t *testing.T) {
	session := daemon.Session{ID: "s", Workspace: "/work"}
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{session}}, &session, "/work", false, nil)
	t.Cleanup(func() { app.Chat.Close() })
	app.Chat.CommandMenu.SetCatalog([]daemon.SessionCommand{{Name: "/live-output", Arguments: []daemon.CommandArgument{{Name: "live_output", Choices: []string{"stream", "capped", "off", "default"}}}}})
	app.ApplyUI(daemon.UIPreferences{LiveOutput: "off", ETag: `"ui-b"`})
	matches := app.Chat.CommandMenu.Matches("/live-output d", len("/live-output d"))
	if len(matches) != 1 || matches[0].Description != "follow the settings: off" {
		t.Fatalf("default reads %+v", matches)
	}
}

// The computers paired with this one, as the start screen lists and opens them.

const (
	deskID = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	fernID = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
)

// settleMachines runs the machine messages cmd leads to, leaving out the
// screens' own reads and timers.
func settleMachines(t *testing.T, app *Workspace, cmd tea.Cmd) {
	t.Helper()
	if cmd == nil {
		return
	}
	switch msg := cmd().(type) {
	case tea.BatchMsg:
		for _, next := range msg {
			settleMachines(t, app, next)
		}
	case machines.OpenedMsg:
		// The attached view's own reads are not this test's.
		app.machineOpened(msg)
	default:
		next, _ := app.machines.Update(&app.SessionPicker, msg)
		settleMachines(t, app, next)
	}
}

func TestPairedMachinesListOpenAndFallBackToTheirCopies(t *testing.T) {
	const there = "019c1234-5678-7000-8000-000000000001"
	desk := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/sessions":
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{testwire.Session(there, testwire.GenerationA, 0)}, "next": nil})
		case "/sessions/" + there:
			_ = json.NewEncoder(w).Encode(testwire.Session(there, testwire.GenerationA, 0))
		case "/settings":
			_ = json.NewEncoder(w).Encode(testwire.Settings())
		default:
			testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
		}
	})
	home := commandTestConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/server/mesh/replicas" {
			testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
			return
		}
		saved := protocol.MeshReplica{Session: "019c1234-5678-7000-8000-000000000002", Owner: fernID, ReadOnly: true, Name: "saved on fern", SyncedAt: 100, HighWater: 1}
		_ = json.NewEncoder(w).Encode(protocol.MeshReplicas{Replicas: []protocol.MeshReplica{saved}, Offers: []protocol.MeshReplicaOffer{}, Failed: []string{}})
	})
	local := daemon.Session{ID: "019c1234-5678-7000-8000-000000000003", Title: "local", Workspace: "/work"}
	var opened []string
	paired := &attach.Machines{
		List: func(context.Context) ([]mesh.Peer, error) {
			return []mesh.Peer{
				{ID: deskID, Name: "desk", Online: true},
				{ID: fernID, Name: "fern", Online: true},
			}, nil
		},
		Open: func(_ context.Context, id string) (*daemon.Connection, error) {
			opened = append(opened, id)
			if id == fernID {
				return nil, errors.New("fern does not answer")
			}
			return desk, nil
		},
	}
	app := NewWorkspace(home, Bootstrap{Machines: paired, Sessions: []daemon.Session{local}}, &local, "/work", false, nil)
	t.Cleanup(func() { app.Close() })
	app.State = AppStateSessionPicker
	app.Client.Update(tea.WindowSizeMsg{Width: 120, Height: 30})
	settleMachines(t, app, app.machines.Load(home, app.listedFilter, true))
	screen := ansi.Strip(app.Client.View().Content)
	for _, want := range []string{"new session on desk", "fern · saved on fern", "saved copies", "Could not list fern"} {
		if !strings.Contains(screen, want) {
			t.Fatalf("the list lacks %q:\n%s", want, screen)
		}
	}
	if strings.Contains(screen, "new session on fern") {
		t.Fatal("offered a session on a machine that does not answer")
	}

	// Leaving the list before the machine answers drops its answer.
	open := func() tea.Cmd { return app.machines.Open(home, &app.SessionPicker, there) }
	late := open()
	app.State = AppStateChat
	settleMachines(t, app, late)
	app.State = AppStateSessionPicker
	if app.attachedTo != nil {
		t.Fatal("an abandoned open took over the screen")
	}
	app.Chat.restoreComposer("half a thought", "")
	settleMachines(t, app, open())
	if app.attachedTo == nil || app.attachedTo.app.ActiveSession.ID != there {
		t.Fatalf("the session did not open on desk, after %v", opened)
	}
	if app.Chat.streamCtx != nil && app.Chat.streamCtx.Err() == nil {
		t.Fatal("the chat under the view kept a stream nobody reads")
	}

	// Escape on desk's list comes home, to the chat as it was left.
	view := app.attachedTo.app
	view.State = AppStateSessionPicker
	leave, _ := view.handleWorkspacePickerCancelMsg()
	app.Client.Update(leave())
	if app.attachedTo != nil || app.State != AppStateSessionPicker || app.Chat.SessionID != local.ID {
		t.Fatal("leaving desk did not return to this computer's list")
	}
	if got := app.Chat.currentDraft().text; got != "half a thought" {
		t.Fatalf("the draft came back as %q", got)
	}
}
