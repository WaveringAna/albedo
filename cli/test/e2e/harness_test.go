//go:build unix

// Package e2e drives a real daemon through the CLI and TUI with a scripted
// model provider. Scenarios isolate provider routes and workspaces; most run
// in parallel. The suite uses Unix signals for daemon teardown and PID checks.
package e2e

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/testutil"
	"albedo/cli/internal/testutil/testwire"
)

// suite is the process-wide fixture: one daemon, one provider server, one
// hermetic home. A restart scenario must update daemonPID.
var suite struct {
	contract  *testwire.Checker
	conn      *daemon.Connection
	provider  *fakeProvider
	root      string // the albedo repository
	cli       string // the freshly built CLI binary
	home      string // hermetic ALBEDO_HOME
	env       []string
	daemonPID int
}

func TestMain(m *testing.M) {
	shutdown, err := bootSuite()
	if err != nil {
		fmt.Fprintln(os.Stderr, "go e2e setup failed:", err)
		if shutdown != nil {
			// The daemon may already be running; take it down either way.
			report, ok := shutdown()
			fmt.Fprintf(os.Stderr, "go e2e teardown after failed setup: %s\n", report)
			if !ok {
				fmt.Fprintln(os.Stderr, "go e2e teardown failed; a daemon may be leaked")
			}
		}
		os.Exit(1)
	}
	code := m.Run()
	report, ok := shutdown()
	if failures := suite.contract.Failures(); len(failures) != 0 {
		for _, failure := range failures {
			fmt.Fprintln(os.Stderr, "OpenAPI:", failure)
		}
		code = 1
	}
	fmt.Printf("go e2e suite: %s\n", report)
	if !ok {
		code = 1
	}
	os.Exit(code)
}

func bootSuite() (func() (string, bool), error) {
	root, err := repoRoot()
	if err != nil {
		return nil, err
	}
	suite.contract, err = testwire.NewChecker()
	if err != nil {
		return nil, fmt.Errorf("loading OpenAPI contract: %w", err)
	}
	temp, err := os.MkdirTemp("", "albedo-go-e2e-")
	if err != nil {
		return nil, err
	}
	teardown := func() (string, bool) { return teardownSuite(temp) }

	home := filepath.Join(temp, "home")
	userHome := filepath.Join(temp, "user-home")
	scratch := filepath.Join(temp, "tmp")
	for _, dir := range []string{home, userHome, scratch} {
		if mkdirErr := os.MkdirAll(dir, 0o700); mkdirErr != nil {
			return teardown, mkdirErr
		}
	}

	// Build the exact CLI the scenarios drive, so the suite never depends on
	// (or races with) a stale cli/bin/albedo.
	suite.cli = filepath.Join(temp, "bin", "albedo")
	build := testutil.Command(context.Background(), "go", "build", "-o", filepath.Dir(suite.cli)+"/", "./cmd/albedo...")
	build.Dir = filepath.Join(root, "cli")
	if out, buildErr := build.CombinedOutput(); buildErr != nil {
		return teardown, fmt.Errorf("building ./cmd/albedo: %w\n%s", buildErr, out)
	}

	launcher, err := snapshotDaemon(root, filepath.Join(temp, "daemon"))
	if err != nil {
		return teardown, err
	}

	suite.root, suite.home = root, home
	suite.env = hermeticEnv(root, home, userHome, scratch, launcher)
	suite.provider = newFakeProvider()
	// Both explicit and background catalogue refreshes stay within the
	// fixture. An empty catalogue leaves native model inference observable.
	extensionConfig, marshalErr := json.Marshal(map[string]any{"models": map[string]any{"refreshHours": 0, "url": suite.provider.server.URL + "/models-dev"}, "modelFacts": map[string]any{"url": nil}})
	if marshalErr != nil {
		return teardown, marshalErr
	}
	if writeErr := os.WriteFile(filepath.Join(home, "extensions.json"), extensionConfig, 0o600); writeErr != nil {
		return teardown, writeErr
	}
	if writeErr := os.WriteFile(filepath.Join(home, "models.json"), []byte(`{}`), 0o600); writeErr != nil {
		return teardown, writeErr
	}

	if _, stderr, startupErr := runCLI("sessions"); startupErr != nil {
		return teardown, bootFailure(startupErr, stderr)
	}
	snap, err := readDaemonSnapshot(home)
	if err != nil {
		return teardown, bootFailure(err, "")
	}
	suite.conn, err = daemon.Attach(context.Background(), snap, func(ctx context.Context) (daemon.ConnectionSnapshot, error) {
		return localdaemon.Rediscover(ctx, home)
	})
	if err != nil {
		return teardown, err
	}
	suite.daemonPID = snap.Pid
	client := suite.conn.HTTPClient()
	client.Transport = suite.contract.Transport(client.Transport)
	return teardown, nil
}

// teardownSuite shuts the daemon down, waits for its process to exit, kills it
// if it must, and removes the hermetic tree. A surviving daemon fails the run,
// because it would poison the next one.
func teardownSuite(temp string) (string, bool) {
	var report []string
	ok := true
	switch snap, err := readDaemonSnapshot(suite.home); {
	case err != nil:
		report = append(report, "daemon record unreadable: "+err.Error())
		if suite.daemonPID != 0 {
			ok = false
			if !awaitExit(suite.daemonPID, 500*time.Millisecond) {
				_ = syscall.Kill(suite.daemonPID, syscall.SIGKILL)
			}
		}
	case suite.conn == nil:
		// Setup never reached the daemon; the parent watcher takes it down
		// when this process exits.
		report = append(report, fmt.Sprintf("daemon %d recorded but never connected", snap.Pid))
	default:
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if err := daemon.StopDaemon(ctx, suite.conn, false); err != nil {
			report = append(report, fmt.Sprintf("shutdown request failed: %v", err))
		}
		if awaitExit(snap.Pid, 15*time.Second) {
			report = append(report, fmt.Sprintf("daemon %d exited cleanly", snap.Pid))
		} else {
			_ = syscall.Kill(snap.Pid, syscall.SIGKILL)
			ok = false
			report = append(report, fmt.Sprintf("daemon %d ignored shutdown and was killed", snap.Pid))
		}
	}
	if suite.provider != nil {
		suite.provider.close()
	}
	_ = os.RemoveAll(temp)
	return strings.Join(report, "; "), ok
}

func awaitExit(pid int, within time.Duration) bool {
	ctx, cancel := context.WithTimeout(context.Background(), within)
	defer cancel()
	return daemon.WaitForExit(ctx, pid) == nil
}

// bootFailure wraps a setup error with the daemon log, the only record of a
// daemon that died before it could publish daemon.json.
func bootFailure(err error, cliStderr string) error {
	log, _ := os.ReadFile(filepath.Join(suite.home, "daemon.log"))
	return fmt.Errorf("%w\ncli: %s\ndaemon.log: %s", err, cliStderr, log)
}

func readDaemonSnapshot(home string) (daemon.ConnectionSnapshot, error) {
	root, err := os.OpenRoot(home)
	if err != nil {
		return daemon.ConnectionSnapshot{}, err
	}
	data, err := root.ReadFile("daemon.json")
	_ = root.Close()
	if err != nil {
		return daemon.ConnectionSnapshot{}, err
	}
	var snap daemon.ConnectionSnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return daemon.ConnectionSnapshot{}, err
	}
	if snap.Port < 1 {
		return daemon.ConnectionSnapshot{}, fmt.Errorf("daemon.json has no port: %s", data)
	}
	return snap, nil
}

func repoRoot() (string, error) {
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		return "", errors.New("cannot locate the e2e source file")
	}
	for dir := filepath.Dir(file); ; dir = filepath.Dir(dir) {
		if _, err := os.Stat(filepath.Join(dir, "apps", "albedo", "gleam.toml")); err == nil {
			return dir, nil
		}
		if parent := filepath.Dir(dir); parent == dir {
			return "", fmt.Errorf("no albedo repository above %s", filepath.Dir(file))
		}
	}
}

// snapshotDaemon returns the launcher the daemon boots from instead of
// `gleam run`: test.sh's snapshot when it passes ALBEDO_TEST_DAEMON, else a
// fresh one in out (see test/snapshot-daemon.sh).
func snapshotDaemon(root, out string) (string, error) {
	if launcher := os.Getenv("ALBEDO_TEST_DAEMON"); launcher != "" {
		return launcher, nil
	}
	launcher, err := testutil.Command(context.Background(), filepath.Join(root, "test", "snapshot-daemon.sh"), out).Output()
	if err != nil {
		if exit, ok := errors.AsType[*exec.ExitError](err); ok {
			return "", fmt.Errorf("snapshotting the daemon: %w\n%s", err, exit.Stderr)
		}
		return "", fmt.Errorf("snapshotting the daemon: %w", err)
	}
	return strings.TrimSpace(string(launcher)), nil
}

// providerEnvironment mirrors the Python harness: provider credentials and
// endpoint/configuration overrides must come from each test's prepare step.
func providerEnvironment(name string) bool {
	if strings.HasSuffix(name, "_API_KEY") || strings.HasSuffix(name, "_TOKEN") {
		return true
	}
	switch name {
	case "ALIBABA_BASE_URL", "COPILOT_GITHUB_WEB", "COPILOT_GITHUB_API",
		"MISTRAL_BASE_URL", "OPENCODE_CONSOLE_SERVER", "OPENCODE_GO_BASE_URL", "OPENCODE_ZEN_BASE_URL", "PERPLEXITY_BASE_URL",
		"AWS_BEARER_TOKEN_BEDROCK", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_PROFILE", "AWS_REGION", "AWS_DEFAULT_REGION",
		"AWS_CONFIG_FILE", "AWS_SHARED_CREDENTIALS_FILE", "GOOGLE_APPLICATION_CREDENTIALS",
		"GOOGLE_VERTEX_PROJECT", "GOOGLE_VERTEX_LOCATION":
		return true
	}
	return false
}

// hermeticEnv builds the environment for every CLI invocation and the daemon
// it spawns: no real home, no inherited albedo state, temporary files inside
// the suite's tree, the snapshot's launcher, and the parent watcher.
func hermeticEnv(root, home, userHome, scratch, daemonExe string) []string {
	var env []string
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		if providerEnvironment(name) || name == "HOME" || name == "TMPDIR" || name == "ERL_FLAGS" || name == "PYTHONPATH" || strings.HasPrefix(name, "ALBEDO_") {
			continue
		}
		env = append(env, kv)
	}
	return append(env,
		"HOME="+userHome,
		"PYTHONPATH="+filepath.Join(root, "test", "fixtures", "uv_release"),
		"TMPDIR="+scratch,
		"ALBEDO_HOME="+home,
		"ALBEDO_PARENT_PID="+strconv.Itoa(os.Getpid()),
		"ALBEDO_ROOT="+root,
		"ALBEDO_DAEMON="+daemonExe,
		"ALBEDO_NO_BROWSER=1",
		"ALBEDO_SYSTEMCTL="+filepath.Join(scratch, "no-systemctl"),
		"ALBEDO_LAUNCHCTL="+filepath.Join(scratch, "no-launchctl"),
		// An OS-picked intake port leaves 8088 to the developer's daemon.
		"ALBEDO_WEBHOOK_PORT=0",
		"ALBEDO_IDLE_SECONDS=10",
		"ALBEDO_KERNEL_GRACE_SECONDS=20",
		"ALBEDO_PRELOAD=0",
		// One daemon serves the whole suite; a standby would only idle.
		"ALBEDO_STANDBY=0",
		// Two schedulers keep a booting test VM from pinning every core.
		"ERL_FLAGS=+S 2:2 +SDcpu 2:2 +sbwt none +sbwtdcpu none +sbwtdio none",
	)
}

// runCLI runs the built binary the way a user would and returns its output.
func runCLI(args ...string) (string, string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	cmd := testutil.Command(ctx, suite.cli, args...)
	cmd.Dir = suite.root
	cmd.Env = suite.env
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	return stdout.String(), stderr.String(), err
}

// fakeProvider scripts the model network. Each scenario registers its own
// route, so one shared httptest server isolates scenarios instead of a daemon
// per test.
type fakeProvider struct {
	server  *httptest.Server
	byName  map[string]*fakeRoute // by provider profile name
	byRoute map[string]*fakeRoute // by path segment under /t/
	seq     int

	mu sync.Mutex
}

// fakeRoute is one scripted profile: a reply function and every request the
// daemon sent to it.
type fakeRoute struct {
	reply    func(request map[string]any) string
	requests []map[string]any // {authorization, model, body}
	mu       sync.Mutex
}

func newFakeProvider() *fakeProvider {
	p := &fakeProvider{
		byName:  make(map[string]*fakeRoute),
		byRoute: make(map[string]*fakeRoute),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/t/", p.serve)
	mux.HandleFunc("/models-dev", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{})
	})
	p.server = httptest.NewServer(mux)
	return p
}

func (p *fakeProvider) close() { p.server.Close() }

// addProfile registers a scripted route and saves it through the daemon,
// which owns config.json and makes the saved profile active; earlier profiles
// stay configured so their sessions keep working.
func (p *fakeProvider) addProfile(name string, reply func(map[string]any) string) error {
	p.mu.Lock()
	p.seq++
	segment := strconv.Itoa(p.seq)
	route := &fakeRoute{reply: reply}
	p.byName[name] = route
	p.byRoute[segment] = route
	p.mu.Unlock()
	return saveAndSelectProvider(context.Background(), suite.conn, name, config.Settings{
		Extension: "openai",
		BaseURL:   p.server.URL + "/t/" + segment,
		APIKey:    "fixture-key",
		Model:     "fixture-model",
		Protocol:  "chat_completions",
	})
}

// requests returns what the daemon sent to the named profile.
func (p *fakeProvider) requests(name string) []map[string]any {
	p.mu.Lock()
	route := p.byName[name]
	p.mu.Unlock()
	if route == nil {
		return nil
	}
	route.mu.Lock()
	defer route.mu.Unlock()
	return slices.Clone(route.requests)
}

func (p *fakeProvider) routeFor(path string) *fakeRoute {
	segment, _, _ := strings.Cut(strings.TrimPrefix(path, "/t/"), "/")
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.byRoute[segment]
}

func (p *fakeProvider) serve(w http.ResponseWriter, r *http.Request) {
	route := p.routeFor(r.URL.Path)
	if route == nil {
		http.NotFound(w, r)
		return
	}
	switch r.Method {
	case http.MethodGet:
		// The models catalog endpoint; scenarios script none.
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte("{}"))
	case http.MethodPost:
		route.serveChat(w, r)
	default:
		http.NotFound(w, r)
	}
}

// serveChat records the request and streams it a scripted reply in the chat
// completions SSE wire format the daemon parses.
func (r *fakeRoute) serveChat(w http.ResponseWriter, req *http.Request) {
	body, err := io.ReadAll(io.LimitReader(req.Body, 4<<20))
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	var decoded map[string]any
	_ = json.Unmarshal(body, &decoded) // record even a malformed body

	if isTitleRequest(decoded) {
		http.Error(w, "title generation not configured", http.StatusBadRequest)
		return
	}

	r.mu.Lock()
	r.requests = append(r.requests, map[string]any{
		"authorization": req.Header.Get("Authorization"),
		"model":         decoded["model"],
		"body":          decoded,
	})
	reply := r.reply
	r.mu.Unlock()

	text := "fixture reply"
	if reply != nil {
		text = reply(decoded)
	}

	w.Header().Set("Content-Type", "text/event-stream")
	flusher, _ := w.(http.Flusher)
	type sseChoice struct {
		Delta        map[string]string `json:"delta"`
		FinishReason *string           `json:"finish_reason"`
		Index        int               `json:"index"`
	}
	type sseChunk struct {
		ID      string      `json:"id"`
		Choices []sseChoice `json:"choices"`
	}
	emit := func(delta map[string]string, finish string) {
		var reason *string
		if finish != "" {
			reason = &finish
		}
		chunk, err := json.Marshal(sseChunk{ID: "fixture", Choices: []sseChoice{{Index: 0, Delta: delta, FinishReason: reason}}})
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_, _ = fmt.Fprintf(w, "data: %s\n\n", chunk)
		if flusher != nil {
			flusher.Flush()
		}
	}
	for _, chunk := range chunks(text, 20) {
		emit(map[string]string{"content": chunk}, "")
	}
	emit(map[string]string{}, "stop")
	_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
}

// --- scenario helpers; new scenarios in this package build on these ---

// conn returns the shared daemon connection and fails if the daemon under it
// is no longer the one this suite booted.
func conn(t *testing.T) *daemon.Connection {
	t.Helper()
	snap, err := readDaemonSnapshot(suite.home)
	if err != nil {
		t.Fatalf("daemon record: %v", err)
	}
	if snap.Pid != suite.daemonPID {
		t.Fatalf("daemon %d replaced the suite daemon %d", snap.Pid, suite.daemonPID)
	}
	return suite.conn
}

// cli runs the built binary and fails the test when it exits non-zero.
func cli(t *testing.T, args ...string) string {
	t.Helper()
	stdout, stderr, err := runCLI(args...)
	if err != nil {
		t.Fatalf("albedo %s: %v\nstdout: %s\nstderr: %s", strings.Join(args, " "), err, stdout, stderr)
	}
	return stdout
}

// newSession creates a session on the test's own provider route, so tests
// running side by side never depend on which profile is active.
func newSession(t *testing.T, workspace string) string {
	t.Helper()
	created, err := daemon.CreateSession(context.Background(), conn(t), daemon.CreateSessionRequest{Workspace: workspace, Provider: t.Name()})
	if err != nil || created.ID == "" {
		t.Fatalf("creating a session on %s: %v", t.Name(), err)
	}
	cleanupSession(t, created.ID)
	return created.ID
}

func cleanupSession(t *testing.T, id string) {
	t.Helper()
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := deleteTestSession(ctx, id)
		if api, ok := errors.AsType[*daemon.APIError](err); ok &&
			(api.StatusCode == http.StatusNotFound || api.StatusCode == http.StatusGone) {
			return
		}
		if err != nil {
			t.Errorf("cleanup session %s: %v", id, err)
		}
	})
}

func deleteTestSession(ctx context.Context, id string) error {
	configuration, err := daemon.GetSessionConfiguration(ctx, suite.conn, id)
	if err != nil {
		return err
	}
	session, err := daemon.GetSession(ctx, suite.conn, id)
	if err != nil {
		return err
	}
	result, err := daemon.DeleteSession(ctx, suite.conn, id, true, daemon.SessionCondition{
		ETag: configuration.ETag, FamilyRevision: session.FamilyRevision,
	})
	if err == nil && !result.OK {
		return errors.New(result.Message)
	}
	return err
}

// providerRoute registers and selects a profile named after the test. Call it
// before t.Parallel(): Go finishes these selections and all serial tests before
// resuming parallel bodies. Those bodies must not depend on the active profile
// or change shared settings. Tests that use defaults, log in, change global
// extensions, or restart the daemon stay serial.
func providerRoute(t *testing.T, reply func(map[string]any) string) string {
	t.Helper()
	if err := suite.provider.addProfile(t.Name(), reply); err != nil {
		t.Fatalf("provider route: %v", err)
	}
	t.Cleanup(func() {
		suite.provider.mu.Lock()
		defer suite.provider.mu.Unlock()
		route := suite.provider.byName[t.Name()]
		delete(suite.provider.byName, t.Name())
		for segment, candidate := range suite.provider.byRoute {
			if candidate == route {
				delete(suite.provider.byRoute, segment)
			}
		}
	})
	return t.Name()
}

// waitIdle waits for the turn to reach the provider before accepting idle:
// a newly submitted turn can be queued while its kernel boots.
func waitIdle(t *testing.T, session, profile string, wantRequests int) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	client := daemon.NewChatClient(conn(t), session)
	settled := errors.New("session settled")
	err := client.Stream(ctx, 0, func(event daemon.StreamEvent) error {
		if event.Type != daemon.EventReset && event.Type != daemon.EventTurnCompleted {
			return nil
		}
		if len(suite.provider.requests(profile)) < wantRequests {
			return nil
		}
		status, _, err := client.GetSessionStatus(ctx)
		if err != nil {
			return err
		}
		if !status.Running {
			return settled
		}
		return nil
	})
	if !errors.Is(err, settled) {
		t.Fatalf("session %s never settled after %d provider requests (got %d): %v",
			session, wantRequests, len(suite.provider.requests(profile)), err)
	}
}

// durableHistorySnapshot reads the daemon's canonical durable history resource.
func durableHistorySnapshot(t *testing.T, session string) []map[string]any {
	t.Helper()
	page, err := daemon.NewChatClient(conn(t), session).History(t.Context(), 0, 200)
	if err != nil {
		t.Fatal(err)
	}
	events := []map[string]any{}
	for _, event := range page.Events {
		events = append(events, map[string]any{"type": string(event.Type), "text": event.Text})
	}
	return events
}

// messageText collects the text of every assistant message event.
func messageText(events []map[string]any) []string {
	var texts []string
	for _, event := range events {
		if event["type"] == "message" {
			if text, _ := event["text"].(string); text != "" {
				texts = append(texts, text)
			}
		}
	}
	return texts
}

// echoReply scripts a provider that echoes the prompt back as assistant text,
// so an assertion on the transcript proves the prompt crossed the whole stack.
func echoReply(request map[string]any) string {
	if prompt := lastUserText(request); prompt != "" {
		return "echo: " + prompt
	}
	return "fixture reply"
}

// stripTimestampPrefix drops the daemon's header: the UTC time, then the
// host's local time unless the host runs on UTC.
func stripTimestampPrefix(text string) string {
	header, body, found := strings.Cut(text, "]\n")
	if !found || !strings.HasPrefix(header, "[") {
		return text
	}
	utc, _, _ := strings.Cut(header[1:], " · ")
	if _, err := time.Parse(time.RFC3339, utc); err != nil {
		return text
	}
	return body
}

// lastUserText finds the prompt the daemon forwarded without its timestamp header.
func lastUserText(request map[string]any) string {
	messages, _ := request["messages"].([]any)
	for _, raw := range slices.Backward(messages) {
		message, _ := raw.(map[string]any)
		if message["role"] != "user" {
			continue
		}
		switch content := message["content"].(type) {
		case string:
			return stripTimestampPrefix(content)
		case []any:
			var parts []string
			for _, part := range content {
				if item, ok := part.(map[string]any); ok {
					if text, _ := item["text"].(string); text != "" {
						parts = append(parts, stripTimestampPrefix(text))
					}
				}
			}
			return strings.Join(parts, " ")
		}
	}
	return ""
}

// chunks splits text into stream-sized pieces.
func chunks(text string, size int) []string {
	var parts []string
	for len(text) > size {
		parts = append(parts, text[:size])
		text = text[size:]
	}
	return append(parts, text)
}

// A test profile edit observes its validator under the same lock as its write.
// Concurrent test profiles remain independent without silently rebasing intent.
var sharedSettingsMu sync.Mutex

func saveAndSelectProvider(ctx context.Context, connection *daemon.Connection, name string, profile config.Settings) error {
	sharedSettingsMu.Lock()
	defer sharedSettingsMu.Unlock()
	settings, err := daemon.GetSettings(ctx, connection)
	if err != nil {
		return err
	}
	return daemon.SaveProvider(ctx, connection, name, profile, settings.ETags["providers"], true)
}

// Auxiliary title requests never consume a scripted main-turn response.
func isTitleRequest(request map[string]any) bool {
	if tools, _ := request["tools"].([]any); len(tools) != 0 {
		return false
	}
	messages, _ := request["messages"].([]any)
	for _, raw := range messages {
		message, ok := raw.(map[string]any)
		if !ok || message["role"] != "user" {
			continue
		}
		content, _ := message["content"].(string)
		var task struct {
			Task    string `json:"task"`
			Message string `json:"message"`
		}
		if json.Unmarshal([]byte(content), &task) == nil && task.Task == "session_title" {
			return true
		}
	}
	return false
}
