//go:build unix

// Replacing a refused endpoint waits for its recorded owner to release the
// home lock. These tests need another process: fcntl locks never conflict
// with their own process, and a reused pid is any other live process.
package localdaemon

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/testutil"
)

func TestEndpointGoneClassifiesClosedProbe(t *testing.T) {
	for _, test := range []struct {
		err  error
		name string
		gone bool
	}{
		{name: "refused", err: syscall.ECONNREFUSED, gone: true},
		{name: "reset", err: syscall.ECONNRESET, gone: true},
		{name: "eof", err: io.EOF, gone: true},
		{name: "broken pipe", err: &net.OpError{Op: "write", Net: "tcp", Err: os.NewSyscallError("write", syscall.EPIPE)}, gone: true},
		{name: "closed keep-alive", err: &url.Error{Op: "Get", URL: "http://127.0.0.1:1/server", Err: errors.New("http: server closed idle connection")}, gone: true},
		{name: "other", err: errors.New("connection timed out"), gone: false},
	} {
		t.Run(test.name, func(t *testing.T) {
			if got := endpointGone(test.err); got != test.gone {
				t.Fatalf("endpointGone(%v) = %v, want %v", test.err, got, test.gone)
			}
		})
	}
}

func TestHomeLockHelperProcess(t *testing.T) {
	home := os.Getenv("ALBEDO_HOME_LOCK_HELPER")
	if home == "" {
		return
	}
	root, err := os.OpenRoot(home)
	if err != nil {
		panic(err)
	}
	file, err := root.OpenFile("daemon.lock", os.O_CREATE|os.O_RDWR, 0o600)
	_ = root.Close()
	if err != nil {
		panic(err)
	}
	// The range SQLite's BEGIN EXCLUSIVE write-locks.
	lock := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: io.SeekStart, Start: sqliteLockOffset + 2, Len: 510}
	if err := syscall.FcntlFlock(file.Fd(), syscall.F_SETLK, &lock); err != nil {
		panic(err)
	}
	fmt.Println("held")
	_, _ = io.Copy(io.Discard, os.Stdin)
	os.Exit(0)
}

// holdHomeLock returns the pid of a process holding home's daemon lock until
// the test ends.
func holdHomeLock(t *testing.T, home string) int {
	t.Helper()
	cmd := testutil.ReexecTest(t.Context(), t, "^TestHomeLockHelperProcess$", "ALBEDO_HOME_LOCK_HELPER="+home)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = stdin.Close()
		_ = cmd.Wait()
	})
	if line, err := bufio.NewReader(stdout).ReadString('\n'); line != "held\n" {
		t.Fatalf("home lock helper did not take the lock: %q, %v", line, err)
	}
	return cmd.Process.Pid
}

func TestDiscoveryTellsStaleRecordFromLiveOwner(t *testing.T) {
	listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	refused := listener.Addr().(*net.TCPAddr).Port
	_ = listener.Close()
	// pid 1 is always alive and, owned by root, answers kill(1, 0) with EPERM:
	// what a recorded pid looks like once another process has reused it.
	for _, test := range []struct {
		name  string
		owner bool
		held  bool
	}{
		{name: "reused pid"},
		{name: "home held by another process", owner: true},
		{name: "home held by the recorded daemon", owner: true, held: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			home := t.TempDir()
			pid := 1
			if test.owner {
				holder := holdHomeLock(t, home)
				if test.held {
					pid = holder
				}
			}
			writeDiscovery(t, home, daemon.ConnectionSnapshot{Pid: pid, Port: refused, Token: "token", Version: daemon.ProtocolVersion})
			found, err := Discover(t.Context(), home)
			if err != nil || found.Kind != Stale {
				t.Fatalf("refused endpoint was not stale: %+v, %v", found, err)
			}
			if held := ownsHome(home, pid); held != test.held {
				t.Fatalf("recorded pid holds the home lock: %t, want %t", held, test.held)
			}
		})
	}
}

// A crashed daemon's port can be bound again by any process, including
// another daemon that refuses this record's token or reports its own pid. That
// answer says nothing about the home once the recorded daemon has exited and
// released the home lock; while something holds the lock it stays a failure.
func TestDiscoveryTreatsAnotherAnswerAtADeadDaemonsPortAsStale(t *testing.T) {
	exited := exec.CommandContext(t.Context(), "true")
	if err := exited.Run(); err != nil {
		t.Fatal(err)
	}
	dead := exited.Process.Pid
	for _, test := range []struct {
		answer  func(http.ResponseWriter)
		name    string
		refusal LocalErrorKind
	}{
		{name: "refused token", answer: func(w http.ResponseWriter) {
			w.WriteHeader(http.StatusUnauthorized)
		}, refusal: AuthenticationFailed},
		{name: "another pid", answer: func(w http.ResponseWriter) {
			_, _ = fmt.Fprintf(w, `{"pid":%d,`+readyServer[1:], os.Getpid())
		}, refusal: InvalidDiscovery},
	} {
		for _, held := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s held=%t", test.name, held), func(t *testing.T) {
				server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { test.answer(w) }))
				defer server.Close()
				home := t.TempDir()
				if held {
					holdHomeLock(t, home)
				}
				snapshot := daemon.ConnectionSnapshot{Pid: dead, Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: daemon.ProtocolVersion, Build: "verified-build"}
				writeDiscovery(t, home, snapshot)
				found, err := Discover(t.Context(), home)
				if !held {
					if err != nil || found.Kind != Stale || found.Snapshot != snapshot {
						t.Fatalf("dead daemon's record was not stale: %+v, %v", found, err)
					}
					return
				}
				if failure, ok := errors.AsType[*LocalError](err); !ok || failure.Kind != test.refusal || found.Kind == Stale {
					t.Fatalf("held home lost its refusal: %+v, %v", found, err)
				}
			})
		}
	}
}

// A real daemon normally exits before cancellation can reach the stop wait.
func TestUpgradeCancellationAfterShutdownDoesNotLaunchReplacement(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_SYSTEMCTL", filepath.Join(home, "no-systemctl"))
	owner := holdHomeLock(t, home)
	executable := filepath.Join(t.TempDir(), "replacement")
	testutil.WriteExecutable(t, executable, "#!/bin/sh\n: > \"$ALBEDO_HOME/replacement-started\"\n")
	t.Setenv("ALBEDO_DAEMON", executable)
	shutdownAcknowledged := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/server":
			_, _ = fmt.Fprint(w, readyServer)
		case "/server/shutdown":
			w.WriteHeader(http.StatusAccepted)
			_, _ = fmt.Fprint(w, `{"instance_id":"instance-a","state":"draining"}`)
			w.(http.Flusher).Flush()
			close(shutdownAcknowledged)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	snapshot := daemon.ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Pid: owner, Token: "token", Version: daemon.ProtocolVersion, Build: "verified-build", Digest: "verified-digest", InstanceID: "instance-a"}
	writeDiscovery(t, home, snapshot)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	finished := make(chan error, 1)
	go func() {
		_, err := Upgrade(ctx, LocalOptions{HomeDir: home}, snapshot)
		finished <- err
	}()
	select {
	case <-shutdownAcknowledged:
	case <-time.After(30 * time.Second):
		t.Fatal("upgrade did not request shutdown")
	}
	// The acknowledged owner deliberately keeps the home lock, holding Upgrade
	// in its exit wait until the caller cancels.
	select {
	case err := <-finished:
		t.Fatalf("upgrade returned before the live process exited: %v", err)
	case <-time.After(50 * time.Millisecond):
	}
	cancel()
	select {
	case err := <-finished:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("upgrade lost cancellation: %v", err)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("upgrade did not cancel its exit wait")
	}
	if _, err := os.Stat(filepath.Join(home, "replacement-started")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("canceled upgrade launched a replacement: %v", err)
	}
}

// A launch hands over only to a standby of its own build that still runs.
// Records are filed by the digest's first 16 characters, so another build
// sharing that prefix must be told apart by the full digest.
func TestALaunchPicksOnlyALiveStandbyOfItsOwnBuild(t *testing.T) {
	own := "0123456789abcdef" + strings.Repeat("a", 48)
	dead := exec.CommandContext(t.Context(), "true")
	if err := dead.Run(); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name   string
		record string
		want   bool
	}{
		{"own build, running", fmt.Sprintf(`{"pid":%d,"digest":%q}`, os.Getpid(), own), true},
		{"another build under the same prefix", fmt.Sprintf(`{"pid":%d,"digest":%q}`, os.Getpid(), "0123456789abcdef"+strings.Repeat("b", 48)), false},
		{"own build, gone", fmt.Sprintf(`{"pid":%d,"digest":%q}`, dead.Process.Pid, own), false},
		{"no pid", fmt.Sprintf(`{"digest":%q}`, own), false},
		{"unreadable", `{`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			base := t.TempDir()
			if err := os.WriteFile(filepath.Join(base, own[:16]+".json"), []byte(tc.record), 0o600); err != nil {
				t.Fatal(err)
			}
			if _, alive := liveStandby(base, own); alive != tc.want {
				t.Fatalf("record %s: picked %v, want %v", tc.record, alive, tc.want)
			}
		})
	}
}

// Concurrent CLI starters, and starters whose wait is cancelled, converge on
// one daemon. The launcher lock lets one starter execute the daemon at a
// time; a daemon that finds the home held exits with ExitHomeInUse, and its
// starter keeps waiting for the record of the one that holds it. A cancelled
// wait leaves the started daemon running (it is detached), so the next
// launch adopts it instead of starting another.
//
// The helper here is the daemon as the launcher sees it: it takes the home
// lock a daemon takes or exits as a contended one does, records each
// execution and whether it took the home, and publishes its record only when
// the test releases it, so every starter is waiting while the cancellations
// land.

func init() {
	gatedStartup = func(home string, child *startupChild) {
		root, err := os.OpenRoot(home)
		if err != nil {
			panic(err)
		}
		defer func() { _ = root.Close() }()
		file, err := root.OpenFile("daemon.lock", os.O_CREATE|os.O_RDWR, 0o600)
		if err != nil {
			panic(err)
		}
		lock := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: io.SeekStart, Start: sqliteLockOffset + 2, Len: 510}
		held := syscall.FcntlFlock(file.Fd(), syscall.F_SETLK, &lock) == nil
		attempts, err := root.OpenFile("attempts", os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			panic(err)
		}
		_, _ = fmt.Fprintln(attempts, os.Getpid(), held)
		_ = attempts.Close()
		child.report(held)
		if !held {
			os.Exit(loginservice.ExitHomeInUse)
		}
		<-child.released
		publishAndServe(home)
	}
}

func TestStartersConvergeOnOneDaemonThatOutlivesCancelledWaits(t *testing.T) {
	for _, schedule := range []struct {
		name string
		// One starter each; true cancels its wait once a daemon was executed.
		cancelled []bool
	}{
		{"two waiting", []bool{false, false}},
		{"three, one cancelled", []bool{false, true, false}},
		{"every wait cancelled", []bool{true, true}},
	} {
		t.Run(schedule.name, func(t *testing.T) {
			scaleStartup(t)
			home, gate := startupHelperWithGate(t, "gated")
			type outcome struct {
				index int
				pid   int
				err   error
			}
			outcomes := make(chan outcome, len(schedule.cancelled))
			cancels := make([]context.CancelFunc, len(schedule.cancelled))
			defer func() {
				for _, cancel := range cancels {
					if cancel != nil {
						cancel()
					}
				}
			}()
			for index := range schedule.cancelled {
				ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
				cancels[index] = cancel
				go func() {
					connection, err := Launch(ctx, LocalOptions{HomeDir: home})
					if err != nil {
						outcomes <- outcome{index, 0, err}
						return
					}
					connection.HTTPClient().CloseIdleConnections()
					outcomes <- outcome{index, connection.Snapshot().Pid, nil}
				}()
			}
			// Every starter is waiting on the executed daemon's record.
			executed := gate.await(t)
			if !executed.held {
				t.Fatal("the first daemon did not take the home lock")
			}
			owner := executed.pid
			for index, cancelled := range schedule.cancelled {
				if cancelled {
					cancels[index]()
				}
			}
			waiting := 0
			for _, cancelled := range schedule.cancelled {
				if cancelled {
					got := <-outcomes
					if !schedule.cancelled[got.index] || !errors.Is(got.err, context.Canceled) {
						t.Fatalf("starter %d ended before the release: %v", got.index, got.err)
					}
				} else {
					waiting++
				}
			}
			executed.peer.release(t)
			for range waiting {
				got := <-outcomes
				if got.err != nil || got.pid != owner {
					t.Fatalf("starter %d did not attach to daemon %d: got %d, %v", got.index, owner, got.pid, got.err)
				}
			}
			// The daemon a cancelled wait left is the one the next launch adopts.
			connection, err := Launch(t.Context(), LocalOptions{HomeDir: home})
			if err != nil {
				t.Fatal(err)
			}
			connection.HTTPClient().CloseIdleConnections()
			if got := connection.Snapshot().Pid; got != owner {
				t.Fatalf("a later launch attached to %d, not %d", got, owner)
			}
			// While a starter holds the launcher lock no other executes a
			// daemon; only a cancelled holder lets the next one try, and
			// what it executes finds the home held and is gone.
			if !slices.Contains(schedule.cancelled, true) && len(attempts(t, home)) != 1 {
				t.Fatalf("starters executed %v, not one daemon", attempts(t, home))
			}
			pending := map[int]bool{}
			for _, executed := range attempts(t, home) {
				if executed.pid != owner {
					if executed.held {
						t.Fatalf("a second daemon %+v took the home beside %d", executed, owner)
					}
					pending[executed.pid] = true
				}
			}
			for len(pending) > 0 {
				executed := gate.await(t)
				select {
				case <-executed.peer.done:
				case <-time.After(10 * time.Second):
					t.Fatalf("daemon %d did not exit after finding the home held", executed.pid)
				}
				delete(pending, executed.pid)
			}
		})
	}
}

// attempts answers each daemon executed, and whether it took the home.
func attempts(t *testing.T, home string) []attempt {
	t.Helper()
	root, err := os.OpenRoot(home)
	if err != nil {
		return nil
	}
	data, err := root.ReadFile("attempts")
	_ = root.Close()
	if err != nil {
		return nil
	}
	var executed []attempt
	for line := range strings.Lines(string(data)) {
		var pid int
		var held bool
		if _, err := fmt.Sscan(line, &pid, &held); err != nil {
			t.Fatal(err)
		}
		executed = append(executed, attempt{pid, held})
	}
	return executed
}

type attempt struct {
	pid  int
	held bool
}
