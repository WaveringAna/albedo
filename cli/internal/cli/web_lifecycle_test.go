// A gateway keeps the binary it started from and reads the new web files from
// disk, so one left running across an upgrade serves a page that does not
// match it. These check that each way of reaching a live gateway replaces a
// detached one that records another build and proves it owns web.json, starts
// the replacement from this installation with the recorded listener, and
// leaves alone a gateway of this build, one in a terminal, and one that
// cannot prove it is this home's gateway. They also check what an automatic
// replacement must not do: stop a gateway before its replacement can start,
// lose its settings when the replacement fails, move its port, carry a
// no-sign-in choice it only used on loopback onto a wider listener, or restart
// a service again and again when the restart keeps the old build. They run in
// process because the build identity, the process start, and the service
// manager are seams an end-to-end test cannot swap.
package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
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

	"albedo/cli/internal/app"
	"albedo/cli/internal/cli/processwatch"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/terminal"
	"albedo/cli/internal/testutil"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
	"pgregory.net/rapid"
)

const thisBuild = "this-build"

// upgradeHome is a private home whose web build reads as thisBuild, with a
// sign-in key, a built web client in ALBEDO_WEB_DIST, and an albedo-web of
// this installation. It returns that executable's path.
func upgradeHome(t *testing.T) (executable string, key []byte) {
	t.Helper()
	t.Setenv("ALBEDO_HOME", t.TempDir())
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	dist := t.TempDir()
	if err := os.WriteFile(filepath.Join(dist, "index.html"), []byte("<!doctype html>"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_WEB_DIST", dist)
	executable = filepath.Join(t.TempDir(), "albedo-web")
	testutil.WriteExecutable(t, executable, "#!/bin/sh\n")
	previousBuild, previousExecutable, previousOwned := webBuild, gatewayExecutable, gatewayOwned
	webBuild = func() string { return thisBuild }
	gatewayExecutable = func() (string, error) { return executable, nil }
	// The stand-in processes are not albedo-web; the proof over HTTP stays.
	gatewayOwned = webui.ProveGateway
	t.Cleanup(func() { webBuild, gatewayExecutable, gatewayOwned = previousBuild, previousExecutable, previousOwned })
	key = []byte(strings.Repeat("ab", 24))
	if err := os.WriteFile(webui.KeyPath(), key, 0o600); err != nil {
		t.Fatal(err)
	}
	return executable, key
}

// fakeGateway stands in for a running gateway: a process whose exit is reaped
// at once, so a stopped gateway stops answering signals, and a listener wired
// as production wires it (serveGateway) that answers the identity challenge
// for that process. A stop request ends the process and closes the listener.
type fakeGateway struct {
	exited <-chan struct{}
	url    string
	secret string
	pid    int
}

func startFakeGateway(t *testing.T) fakeGateway {
	t.Helper()
	return startFakeGatewayContext(t.Context(), t)
}

func startFakeGatewayContext(parent context.Context, t *testing.T) fakeGateway {
	t.Helper()
	bg := context.WithoutCancel(parent)
	process := exec.CommandContext(bg, "sleep", "60")
	if err := process.Start(); err != nil {
		t.Fatal(err)
	}
	exited := make(chan struct{})
	go func() { _ = process.Wait(); close(exited) }()
	t.Cleanup(func() { _ = process.Process.Kill(); <-exited })
	return serveFakeGatewayContext(bg, t, process.Process, exited)
}

// serveFakeGateway serves the identity route for process until a stop
// request kills it.
func serveFakeGateway(t *testing.T, process *os.Process, exited <-chan struct{}) fakeGateway {
	t.Helper()
	return serveFakeGatewayContext(t.Context(), t, process, exited)
}

func serveFakeGatewayContext(parent context.Context, t *testing.T, process *os.Process, exited <-chan struct{}) fakeGateway {
	t.Helper()
	listener, err := (&net.ListenConfig{}).Listen(parent, "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, shutdown := context.WithCancel(parent)
	identity := &webui.Identity{Secret: webui.NewGatewaySecret(), PID: process.Pid, Stop: func() {
		_ = process.Kill()
		shutdown()
	}}
	served := make(chan struct{})
	go func() {
		defer close(served)
		_ = serveGateway(ctx, listener, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == webui.IdentityPath {
				identity.ServeHTTP(w, r)
			}
		}))
	}()
	t.Cleanup(func() { shutdown(); <-served })
	return fakeGateway{pid: process.Pid, exited: exited, url: "http://" + listener.Addr().String(), secret: identity.Secret}
}

// record is the manifest a detached gateway of build writes for options.
func (g fakeGateway) record(options webui.Options, build, listen string) webui.Manifest {
	return webui.Manifest{Options: options, PID: g.pid, URL: g.url, Build: build, Secret: g.secret, Mode: webui.LaunchDetached, Listen: listen}
}

func running(exited <-chan struct{}) bool {
	select {
	case <-exited:
		return false
	default:
		return true
	}
}

func waitExited(t *testing.T, exited <-chan struct{}) {
	t.Helper()
	select {
	case <-exited:
	case <-time.After(10 * time.Second):
		t.Fatal("the old gateway is still running")
	}
}

func writeGateway(t *testing.T, path string, manifest webui.Manifest) {
	t.Helper()
	if err := webui.WriteManifest(path, manifest); err != nil {
		t.Fatal(err)
	}
}

// launchedOptions reads a detached gateway's command line the way the gateway
// does, through the web command's own flags.
func launchedOptions(t *testing.T, args []string) webui.Options {
	t.Helper()
	var opts webRunOptions
	command := &cobra.Command{Use: "web"}
	registerWebFlags(command, &opts)
	if err := command.ParseFlags(args); err != nil {
		t.Fatalf("the gateway would refuse %q: %v", args, err)
	}
	flags := command.Flags()
	if serve, _ := flags.GetBool("serve"); !serve {
		t.Fatalf("%q does not start a detached gateway", args)
	}
	var options webui.Options
	options.Port, _ = flags.GetInt("port")
	options.Allow, _ = flags.GetStringArray("allow")
	options.Local, _ = flags.GetBool("local")
	options.BindURL, _ = flags.GetString("bind-url")
	options.Public, _ = flags.GetString("public-url")
	options.TailnetHTTPS, _ = flags.GetBool("tailnet-https")
	if flags.Changed("no-auth") {
		noAuth, _ := flags.GetBool("no-auth")
		options.NoAuthOverride = &noAuth
	}
	// The gateway records the port it bound: a bind URL's port wins over
	// --port, and a replacement's port stands in for port 0 (0 here means
	// whatever port was free).
	if bind, err := (webSelection{}).bindFor(options); err != nil {
		t.Fatal(err)
	} else if bind.Port() != "" {
		options.Port, err = strconv.Atoi(bind.Port())
		if err != nil {
			t.Fatal(err)
		}
		if options.Port == 0 {
			options.Port, _ = flags.GetInt("replace-port")
		}
	}
	return options
}

func sameListener(a, b webui.Options) bool {
	return a.Port == b.Port && a.BindURL == b.BindURL && a.Local == b.Local && a.SameAllow(b) &&
		a.Public == b.Public && a.TailnetHTTPS == b.TailnetHTTPS && sameAuthOverride(a, b)
}

// fakeStarts replaces the detached start: each launch starts a fake gateway
// that records the options its command line carries and thisBuild.
func fakeStarts(t *testing.T, fail error) *[]gatewayLaunch {
	t.Helper()
	var launches []gatewayLaunch
	previous := startWebGateway
	startWebGateway = func(ctx context.Context, launch gatewayLaunch) error {
		launches = append(launches, launch)
		if fail != nil {
			return fail
		}
		replacement := startFakeGatewayContext(ctx, t)
		record := replacement.record(launchedOptions(t, launch.Args), thisBuild, "127.0.0.1")
		record.WebDist = launch.WebDist
		writeGateway(t, webui.ManifestPath(), record)
		return nil
	}
	t.Cleanup(func() { startWebGateway = previous })
	return &launches
}

var upgradeEntries = map[string]func(t *testing.T) error{
	"albedo web": func(t *testing.T) error {
		t.Helper()
		streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
		return ExecuteComponent(t.Context(), WebRoot, []string{"--no-open"}, Dependencies{}, streams)
	},
	"daemon upgrade": func(t *testing.T) error {
		t.Helper()
		_, err := ReplaceStaleWeb(t.Context(), "")
		return err
	},
}

func TestAGatewayFromAnotherBuildIsReplaced(t *testing.T) {
	keyless := true
	// Each recorded listener and what its replacement must listen on.
	listeners := map[string]struct {
		listen string
		// webTOML is the bind URL saved in web.toml, if any.
		webTOML        string
		recorded, want webui.Options
	}{
		"networks": {
			listen:   "0.0.0.0",
			recorded: webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8"}, NoAuthOverride: &keyless},
			want:     webui.Options{Port: 4317, Allow: []string{"10.0.0.0/8"}, NoAuthOverride: &keyless},
		},
		// The replacement keeps the bound port, and web.json keeps the
		// selection of any free port, so it still matches web.toml.
		"any free port": {
			listen:   "127.0.0.1",
			recorded: webui.Options{Port: 41234, BindURL: "http://127.0.0.1:0"},
			want:     webui.Options{Port: 41234, BindURL: "http://127.0.0.1:0"},
		},
		"any free port from web.toml": {
			listen:   "127.0.0.1",
			recorded: webui.Options{Port: 41234, BindURL: "http://127.0.0.1:0"},
			want:     webui.Options{Port: 41234, BindURL: "http://127.0.0.1:0"},
			webTOML:  "http://127.0.0.1:0",
		},
	}
	for name, run := range upgradeEntries {
		for listenerName, listener := range listeners {
			for _, test := range []struct {
				record   func(fakeGateway, webui.Manifest) webui.Manifest
				name     string
				replaced bool
			}{
				{name: "older build", record: func(_ fakeGateway, m webui.Manifest) webui.Manifest { m.Build = "older-build"; return m }, replaced: true},
				{name: "this build", record: func(_ fakeGateway, m webui.Manifest) webui.Manifest { m.Build = thisBuild; return m }},
				{name: "from before the identity", record: func(_ fakeGateway, m webui.Manifest) webui.Manifest {
					return webui.Manifest{Options: m.Options, PID: m.PID, URL: m.URL}
				}},
				{name: "in a terminal", record: func(_ fakeGateway, m webui.Manifest) webui.Manifest {
					m.Build, m.Mode = "older-build", webui.LaunchForeground
					return m
				}},
				{name: "another listener on the port", record: func(_ fakeGateway, m webui.Manifest) webui.Manifest {
					m.Build, m.Secret = "older-build", webui.NewGatewaySecret()
					return m
				}},
			} {
				t.Run(name+"/"+listenerName+"/"+test.name, func(t *testing.T) {
					executable, key := upgradeHome(t)
					if listener.webTOML != "" {
						if err := os.WriteFile(filepath.Join(config.HomeDir(), "web.toml"), []byte("[web]\nbind_url = \""+listener.webTOML+"\"\n"), 0o600); err != nil {
							t.Fatal(err)
						}
					}
					old := startFakeGateway(t)
					writeGateway(t, webui.ManifestPath(), test.record(old, old.record(listener.recorded, "", listener.listen)))
					launches := fakeStarts(t, nil)
					err := run(t)
					if !test.replaced {
						if err != nil && !errors.Is(err, errReplaceByHand) && !errors.Is(err, errUnprovenListener) {
							t.Fatal(err)
						}
						if len(*launches) != 0 || !running(old.exited) {
							t.Fatalf("replaced a gateway it must leave alone: %d starts", len(*launches))
						}
						return
					}
					if err != nil {
						t.Fatal(err)
					}
					waitExited(t, old.exited)
					if len(*launches) != 1 {
						t.Fatalf("started %d gateways, want 1", len(*launches))
					}
					launch := (*launches)[0]
					if launch.Executable != executable {
						t.Fatalf("started %s, want this installation's %s", launch.Executable, executable)
					}
					if got := launchedOptions(t, launch.Args); !sameListener(got, listener.want) {
						t.Fatalf("replacement listens with %+v, want %+v", got, listener.want)
					}
					replacement, err := webui.ReadManifest(webui.ManifestPath())
					if err != nil || replacement.PID == old.pid || replacement.Build != thisBuild || !webui.ManifestAlive(replacement) {
						t.Fatalf("web.json after the replacement: %+v, %v", replacement, err)
					}
					if replacement.Port != listener.want.Port || replacement.BindURL != listener.want.BindURL {
						t.Fatalf("web.json records port %d and bind URL %q, want %d and %q", replacement.Port, replacement.BindURL, listener.want.Port, listener.want.BindURL)
					}
					if saved, err := os.ReadFile(webui.KeyPath()); err != nil || string(saved) != string(key) {
						t.Fatalf("sign-in key %q, %v after the replacement", saved, err)
					}
					// The replacement records this build, so it is reused.
					if err := run(t); err != nil {
						t.Fatal(err)
					}
					if len(*launches) != 1 {
						t.Fatalf("replaced the replacement: %d starts", len(*launches))
					}
				})
			}
		}
	}
}

// A replacement that cannot start must not take the working gateway down:
// what it needs is checked first, the old gateway's web files are used when
// this shell names none, and a start that fails after the stop keeps the
// settings for the next albedo web.
func TestAFailedReplacementKeepsTheGateway(t *testing.T) {
	options := webui.Options{Port: 5000, Allow: []string{"10.0.0.0/8"}}
	for name, run := range upgradeEntries {
		t.Run(name+"/web files from the old gateway", func(t *testing.T) {
			upgradeHome(t)
			recordedDist := os.Getenv("ALBEDO_WEB_DIST")
			t.Setenv("ALBEDO_WEB_DIST", "")
			old := startFakeGateway(t)
			record := old.record(options, "older-build", "0.0.0.0")
			record.WebDist = recordedDist
			writeGateway(t, webui.ManifestPath(), record)
			launches := fakeStarts(t, nil)
			if err := run(t); err != nil {
				t.Fatal(err)
			}
			if len(*launches) != 1 || (*launches)[0].WebDist != recordedDist {
				t.Fatalf("launches %+v, want one serving %s", *launches, recordedDist)
			}
		})
		t.Run(name+"/no web files", func(t *testing.T) {
			upgradeHome(t)
			t.Setenv("ALBEDO_WEB_DIST", t.TempDir())
			old := startFakeGateway(t)
			writeGateway(t, webui.ManifestPath(), old.record(options, "older-build", "0.0.0.0"))
			launches := fakeStarts(t, nil)
			if err := run(t); err == nil {
				t.Fatal("a replacement without web files succeeded")
			}
			if len(*launches) != 0 || !running(old.exited) {
				t.Fatalf("the old gateway was stopped for a replacement that could not start (%d starts)", len(*launches))
			}
		})
		// A gateway that outlives the grace period and is killed has exited, so
		// its replacement starts, and a replacement that then fails is
		// restored with the old options. One whose exit is not established
		// may still serve, so nothing starts and its record stays.
		for _, test := range []struct {
			name      string
			exitsOn   []syscall.Signal
			startFail bool
		}{
			{name: "killed", exitsOn: []syscall.Signal{syscall.SIGKILL}},
			{name: "killed and the start fails", exitsOn: []syscall.Signal{syscall.SIGKILL}, startFail: true},
			{name: "exit not established"},
		} {
			t.Run(name+"/"+test.name, func(t *testing.T) {
				upgradeHome(t)
				old := startFakeGateway(t)
				writeGateway(t, webui.ManifestPath(), old.record(options, "older-build", "0.0.0.0"))
				model := modelProcesses(t)
				for _, signal := range test.exitsOn {
					model.exitsOn[signal] = true
				}
				var fail error
				if test.startFail {
					fail = errors.New("the replacement exited")
				}
				launches := fakeStarts(t, fail)
				err := run(t)
				if len(test.exitsOn) == 0 {
					if err == nil || len(*launches) != 0 {
						t.Fatalf("replaced a gateway that may still serve: %v, %d starts", err, len(*launches))
					}
					if kept, readErr := webui.ReadManifest(webui.ManifestPath()); readErr != nil || kept.PID != old.pid || kept.Restore {
						t.Fatalf("web.json after an uncertain stop: %+v, %v", kept, readErr)
					}
					return
				}
				if len(*launches) != 1 {
					t.Fatalf("started %d gateways after a forced stop, want 1", len(*launches))
				}
				if !test.startFail {
					if err != nil {
						t.Fatal(err)
					}
					return
				}
				if err == nil {
					t.Fatal("a failed replacement reported success")
				}
				restarts := fakeStarts(t, nil)
				if err := upgradeEntries["albedo web"](t); err != nil {
					t.Fatal(err)
				}
				if len(*restarts) != 1 || !sameListener(launchedOptions(t, (*restarts)[0].Args), options) {
					t.Fatalf("restored with %+v, want one start with %+v", *restarts, options)
				}
			})
		}
		t.Run(name+"/start fails", func(t *testing.T) {
			upgradeHome(t)
			old := startFakeGateway(t)
			writeGateway(t, webui.ManifestPath(), old.record(options, "older-build", "0.0.0.0"))
			fakeStarts(t, errors.New("the replacement exited"))
			if err := run(t); err == nil {
				t.Fatal("a failed replacement reported success")
			}
			waitExited(t, old.exited)
			// The next albedo web starts the gateway again as it was.
			launches := fakeStarts(t, nil)
			if err := upgradeEntries["albedo web"](t); err != nil {
				t.Fatal(err)
			}
			if len(*launches) != 1 {
				t.Fatalf("started %d gateways, want 1", len(*launches))
			}
			if got := launchedOptions(t, (*launches)[0].Args); !sameListener(got, options) {
				t.Fatalf("restored with %+v, want %+v", got, options)
			}
		})
	}
}

// processModel stands in for the kernel's process table. Each PID holds a
// numbered incarnation; a handle binds to the incarnation that held the PID
// when it was opened, and every signal is recorded against the incarnation it
// reached. Hooks let a test hand the PID to a successor at the points where a
// bare-PID signal would race.
type processModel struct {
	incarnation map[int]int
	dead        map[[2]int]bool
	signals     map[[2]int][]syscall.Signal
	// exitsOn is the signals the first incarnation exits on.
	exitsOn map[syscall.Signal]bool
	// afterProof runs after the proof made while a handle is held. onWait
	// runs as each wait (numbered from 0) begins, and afterWait once it has
	// seen whether the process exited.
	afterProof func()
	onWait     func(call int)
	afterWait  func(call int)
	open       int
	waits      int
	mu         sync.Mutex
}

func modelProcesses(t *testing.T) *processModel {
	t.Helper()
	model := &processModel{incarnation: map[int]int{}, dead: map[[2]int]bool{}, signals: map[[2]int][]syscall.Signal{}, exitsOn: map[syscall.Signal]bool{}}
	previousOpen, previousOwned := openProcess, gatewayOwned
	openProcess = func(pid int) (processwatch.Handle, error) {
		model.mu.Lock()
		defer model.mu.Unlock()
		model.open++
		return &modelHandle{model: model, key: [2]int{pid, model.incarnation[pid]}}, nil
	}
	gatewayOwned = func(manifest webui.Manifest) bool {
		owned := previousOwned(manifest)
		model.mu.Lock()
		held := model.open > 0
		hook := model.afterProof
		model.mu.Unlock()
		if held && hook != nil {
			hook()
		}
		return owned
	}
	t.Cleanup(func() { openProcess, gatewayOwned = previousOpen, previousOwned })
	return model
}

// replace ends the process at pid and gives the PID to a successor.
func (m *processModel) replace(pid int) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.dead[[2]int{pid, m.incarnation[pid]}] = true
	m.incarnation[pid]++
}

// received is the signals incarnation got at pid.
func (m *processModel) received(pid, incarnation int) []syscall.Signal {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.signals[[2]int{pid, incarnation}]
}

type modelHandle struct {
	model *processModel
	key   [2]int
}

func (h *modelHandle) Signal(signal syscall.Signal) error {
	m := h.model
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.dead[h.key] {
		return processwatch.ErrGone
	}
	m.signals[h.key] = append(m.signals[h.key], signal)
	if h.key[1] == 0 && m.exitsOn[signal] || signal == syscall.SIGKILL && h.key[1] > 0 {
		m.dead[h.key] = true
	}
	return nil
}

func (h *modelHandle) Wait(time.Duration) bool {
	m := h.model
	m.mu.Lock()
	call, before, after := m.waits, m.onWait, m.afterWait
	m.waits++
	m.mu.Unlock()
	if before != nil {
		before(call)
	}
	m.mu.Lock()
	exited := m.dead[h.key]
	m.mu.Unlock()
	if after != nil {
		after(call)
	}
	return exited
}

func (h *modelHandle) Close() error {
	h.model.mu.Lock()
	h.model.open--
	h.model.mu.Unlock()
	return nil
}

// A gateway is stopped through a hold on its process taken before its proof.
// When another process takes the PID after the proof, during the grace
// period, or before the kill, that process gets no signal, and the
// replacement still starts because the gateway is known to have exited.
func TestAReusedPIDGetsNoSignal(t *testing.T) {
	for name, run := range upgradeEntries {
		for _, test := range []struct {
			name  string
			setup func(*processModel, int)
			// signals the gateway itself receives.
			want []syscall.Signal
		}{
			{name: "taken after the proof", setup: func(m *processModel, pid int) {
				m.afterProof = func() { m.replace(pid) }
			}},
			{name: "taken during the grace period", setup: func(m *processModel, pid int) {
				m.onWait = func(call int) {
					if call == 0 {
						m.replace(pid)
					}
				}
			}, want: []syscall.Signal{syscall.SIGTERM}},
			{name: "taken before the kill", setup: func(m *processModel, pid int) {
				m.afterWait = func(call int) {
					if call == 0 {
						m.replace(pid)
					}
				}
			}, want: []syscall.Signal{syscall.SIGTERM}},
		} {
			t.Run(name+"/"+test.name, func(t *testing.T) {
				upgradeHome(t)
				old := startFakeGateway(t)
				writeGateway(t, webui.ManifestPath(), old.record(webui.Options{Port: 4317}, "older-build", "127.0.0.1"))
				model := modelProcesses(t)
				test.setup(model, old.pid)
				launches := fakeStarts(t, nil)
				err := run(t)
				if got := model.received(old.pid, 1); len(got) != 0 {
					t.Fatalf("the process that took the PID got %v", got)
				}
				if got := model.received(old.pid, 0); !slices.Equal(got, test.want) {
					t.Fatalf("the gateway got %v, want %v", got, test.want)
				}
				if err != nil {
					t.Fatal(err)
				}
				if len(*launches) != 1 {
					t.Fatalf("started %d gateways, want 1", len(*launches))
				}
			})
		}
	}
}

// --stop and --new-link signal only a gateway that proves it owns web.json. A
// listener on the recorded port that cannot prove it gets nothing, and keeps
// its record and the key.
func TestStopAndNewLinkSignalNothingWithoutAProof(t *testing.T) {
	for _, args := range [][]string{{"--stop"}, {"--new-link", "--no-open"}} {
		t.Run(args[0], func(t *testing.T) {
			_, key := upgradeHome(t)
			old := startFakeGateway(t)
			record := old.record(webui.Options{Port: 4317}, thisBuild, "127.0.0.1")
			record.Secret = webui.NewGatewaySecret()
			writeGateway(t, webui.ManifestPath(), record)
			model := modelProcesses(t)
			launches := fakeStarts(t, nil)
			streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
			err := ExecuteComponent(t.Context(), WebRoot, args, Dependencies{}, streams)
			if !errors.Is(err, errUnprovenGateway) {
				t.Fatalf("returned %v, want the unproven gateway error", err)
			}
			if got := model.received(old.pid, 0); len(got) != 0 {
				t.Fatalf("an unproven gateway got %v", got)
			}
			if !running(old.exited) || len(*launches) != 0 {
				t.Fatalf("the recorded process stopped or a gateway started (%d starts)", len(*launches))
			}
			if kept, err := webui.ReadManifest(webui.ManifestPath()); err != nil || kept.PID != old.pid {
				t.Fatalf("web.json after the refusal: %+v, %v", kept, err)
			}
			if saved, err := os.ReadFile(webui.KeyPath()); err != nil || string(saved) != string(key) {
				t.Fatalf("sign-in key %q, %v after the refusal", saved, err)
			}
		})
	}
}

// A refusal says which case the recorded gateway is in, so the user knows
// where to stop it: a terminal, a service manager, a release from before the
// ownership check, or a process that may not be the gateway at all.
func TestARefusalSaysHowToStopTheGateway(t *testing.T) {
	for _, test := range []struct {
		name, mode string
		noSecret   bool
		want       handStopCase
	}{
		{name: "in a terminal", mode: webui.LaunchForeground, want: handStopTerminal},
		{name: "under a service manager", mode: webui.LaunchService, want: handStopService},
		{name: "from before the check", mode: "", noSecret: true, want: handStopOlder},
		{name: "detached", mode: webui.LaunchDetached, want: handStopUnknown},
	} {
		t.Run(test.name, func(t *testing.T) {
			upgradeHome(t)
			old := startFakeGateway(t)
			record := old.record(webui.Options{Port: 4317}, thisBuild, "127.0.0.1")
			record.Mode, record.Secret = test.mode, webui.NewGatewaySecret()
			if test.noSecret {
				record.Secret = ""
			}
			writeGateway(t, webui.ManifestPath(), record)
			streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
			err := ExecuteComponent(t.Context(), WebRoot, []string{"--stop"}, Dependencies{}, streams)
			var refusal *handStopError
			if !errors.As(err, &refusal) || refusal.kind != test.want || refusal.pid != old.pid {
				t.Fatalf("returned %#v, want case %d for pid %d", err, test.want, old.pid)
			}
		})
	}
}

// Without a PID-bound handle (outside Linux), a listener that cannot prove it
// is the recorded gateway is asked nothing, and its process keeps running.
func TestStopWithoutAProcessHandleRefusesAnUnprovenGateway(t *testing.T) {
	upgradeHome(t)
	previous := openProcess
	openProcess = func(int) (processwatch.Handle, error) { return nil, processwatch.ErrUnavailable }
	t.Cleanup(func() { openProcess = previous })
	old := startFakeGateway(t)
	record := old.record(webui.Options{Port: 4317}, thisBuild, "127.0.0.1")
	record.Secret = webui.NewGatewaySecret()
	writeGateway(t, webui.ManifestPath(), record)
	streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
	err := ExecuteComponent(t.Context(), WebRoot, []string{"--stop"}, Dependencies{}, streams)
	if !errors.Is(err, errUnprovenGateway) || !running(old.exited) {
		t.Fatalf("an unproven gateway: %v, running %v", err, running(old.exited))
	}
}

// Without a PID-bound signal handle, --stop asks the proven gateway to stop
// itself and is answered by its exit. The CLI watches for that exit from
// before the request, so a gateway that exits but is not yet reaped, which
// still holds its PID, counts as stopped instead of running out the grace
// period.
func TestAStopRequestSeesTheExitOfAnUnreapedGateway(t *testing.T) {
	upgradeHome(t)
	previous := openProcess
	openProcess = func(int) (processwatch.Handle, error) { return nil, processwatch.ErrUnavailable }
	t.Cleanup(func() { openProcess = previous })
	process := exec.CommandContext(t.Context(), "sleep", "60")
	if err := process.Start(); err != nil {
		t.Fatal(err)
	}
	// Nothing reaps the process until the command returns, so once killed
	// it stays a zombie under its PID.
	reaped := make(chan struct{})
	reap := sync.OnceFunc(func() { go func() { _ = process.Wait(); close(reaped) }() })
	t.Cleanup(func() { _ = process.Process.Kill(); reap(); <-reaped })
	gateway := serveFakeGateway(t, process.Process, nil)
	writeGateway(t, webui.ManifestPath(), gateway.record(webui.Options{Port: 4317}, thisBuild, "127.0.0.1"))
	streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
	result := make(chan error, 1)
	go func() {
		result <- ExecuteComponent(t.Context(), WebRoot, []string{"--stop"}, Dependencies{}, streams)
	}()
	select {
	case err := <-result:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(webGrace / 2):
		reap()
		err := <-result
		t.Fatalf("stop did not return while the process was unreaped: %v", err)
	}
	reap()
	waitExited(t, reaped)
}

// A sign-in link goes only to a listener that proves it is the recorded
// gateway. Another listener on the recorded port gets no key in the output and
// no browser, whether the record looks stale or current, and the recorded
// process keeps running. A gateway in a terminal proves itself, so the command
// attaches to it even though it may not replace it.
func TestAnUnprovenListenerGetsNoSignInLink(t *testing.T) {
	for _, test := range []struct {
		name, build, mode string
		proven            bool
	}{
		{name: "older build", build: "older-build", mode: webui.LaunchDetached},
		{name: "this build", build: thisBuild, mode: webui.LaunchDetached},
		{name: "proven in a terminal", build: thisBuild, mode: webui.LaunchForeground, proven: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			_, key := upgradeHome(t)
			old := startFakeGateway(t)
			record := old.record(webui.Options{Port: 4317}, test.build, "127.0.0.1")
			record.Mode = test.mode
			if !test.proven {
				record.Secret = webui.NewGatewaySecret()
			}
			writeGateway(t, webui.ManifestPath(), record)
			launches := fakeStarts(t, nil)
			var out strings.Builder
			var opened []string
			deps := Dependencies{Terminal: &terminal.Service{OpenBrowser: func(link string) { opened = append(opened, link) }}}
			streams := Streams{In: strings.NewReader(""), Out: &out, Err: io.Discard}
			err := ExecuteComponent(t.Context(), WebRoot, nil, deps, streams)
			if !running(old.exited) || len(*launches) != 0 {
				t.Fatalf("the recorded process stopped or a gateway started (%d starts)", len(*launches))
			}
			if test.proven {
				if err != nil || len(opened) != 1 || !strings.Contains(opened[0], string(key)) {
					t.Fatalf("a proven gateway: %v, opened %q", err, opened)
				}
				return
			}
			if !errors.Is(err, errUnprovenListener) {
				t.Fatalf("returned %v, want the unproven listener error", err)
			}
			if strings.Contains(out.String(), string(key)) || len(opened) != 0 {
				t.Fatalf("an unproven listener got the key: output %q, opened %q", out.String(), opened)
			}
		})
	}
}

// An update can change only the web files: a gateway of this build that
// serves another directory than the one a start would select is replaced
// with the new directory, and the replacement is then reused.
func TestAGatewayServingOtherWebFilesIsReplaced(t *testing.T) {
	for name, run := range upgradeEntries {
		t.Run(name, func(t *testing.T) {
			upgradeHome(t)
			selected := os.Getenv("ALBEDO_WEB_DIST")
			previous := t.TempDir()
			if err := os.WriteFile(filepath.Join(previous, "index.html"), []byte("<!doctype html>"), 0o600); err != nil {
				t.Fatal(err)
			}
			old := startFakeGateway(t)
			record := old.record(webui.Options{Port: 4317}, thisBuild, "127.0.0.1")
			record.WebDist = previous
			writeGateway(t, webui.ManifestPath(), record)
			launches := fakeStarts(t, nil)
			if err := run(t); err != nil {
				t.Fatal(err)
			}
			if len(*launches) != 1 || (*launches)[0].WebDist != selected {
				t.Fatalf("launches %+v, want one serving %s", *launches, selected)
			}
			waitExited(t, old.exited)
			if err := run(t); err != nil {
				t.Fatal(err)
			}
			if len(*launches) != 1 {
				t.Fatalf("replaced the replacement: %d starts", len(*launches))
			}
		})
	}
}

// drawRecorded draws a gateway as it was started and what it reached, and
// reports whether it served beyond loopback.
func drawRecorded(t *rapid.T) (webui.Manifest, bool) {
	var options webui.Options
	options.Port = rapid.SampledFrom([]int{4317, 41234}).Draw(t, "bound port")
	switch rapid.IntRange(0, 2).Draw(t, "no-auth") {
	case 1:
		options.NoAuthOverride = new(true)
	case 2:
		options.NoAuthOverride = new(false)
	}
	host := rapid.SampledFrom([]string{"", "127.0.0.1", "0.0.0.0"}).Draw(t, "bind host")
	if host != "" {
		options.BindURL = "http://" + host + ":" + rapid.SampledFrom([]string{"0", "4317"}).Draw(t, "bind port")
	}
	options.Local = host != "0.0.0.0" && rapid.Bool().Draw(t, "local")
	if !options.Local && rapid.Bool().Draw(t, "allow") {
		options.Allow = []string{"10.0.0.0/8"}
	}
	switch rapid.IntRange(0, 2).Draw(t, "publish") {
	case 1:
		options.Public = "https://albedo.example"
	case 2:
		options.TailnetHTTPS = !options.Local
	}
	manifest := webui.Manifest{Options: options}
	if rapid.Bool().Draw(t, "from before the listener was recorded") {
		return manifest, false
	}
	// A gateway that could reach a network either did (Tailscale up, an
	// address in the allowed network) or did not.
	wide := host == "0.0.0.0" || host == "" && !options.Local && rapid.Bool().Draw(t, "found a network")
	manifest.Listen = "127.0.0.1"
	if wide {
		manifest.Listen = "0.0.0.0"
		manifest.Addresses = []string{"100.64.1.2"}
	}
	return manifest, wide || options.Public != "" || options.TailnetHTTPS
}

// mayReachBeyondLoopback models the widest listener a start with options can
// take: a loopback bind URL or --local without a bind URL stays on loopback,
// anything else may find the tailnet or a network, and a published origin
// reaches past it.
func mayReachBeyondLoopback(options webui.Options) bool {
	if options.Public != "" || options.TailnetHTTPS {
		return true
	}
	if options.BindURL != "" {
		bind, _ := url.Parse(options.BindURL)
		return bind.Hostname() != "127.0.0.1"
	}
	return !options.Local || len(options.Allow) > 0
}

// An automatic replacement and a relaunch from web.json start from what the
// recorded gateway reached. A no-sign-in gateway that only served loopback
// must not come back reachable beyond loopback without sign-in; one that was
// chosen for a wider listener keeps it. Only the sign-in choice changes; a
// bind URL keeps asking for any free port (replacementPort keeps the bound one).
func TestAReplacementDoesNotWidenNoSignIn(t *testing.T) {
	t.Setenv("ALBEDO_HOME", t.TempDir())
	property.Check(t, func(t *rapid.T) {
		recorded, served := drawRecorded(t)
		command := newWeb(Dependencies{})
		if err := command.ParseFlags(nil); err != nil {
			t.Fatal(err)
		}
		for name, got := range map[string]webui.Options{
			"replacement": replacementOptions(recorded),
			"relaunch":    relaunchOptions(command, recorded, webui.Options{Port: 4317}, webSelection{}),
		} {
			// webWithoutAuth on the widest bind decides sign-in at start.
			widest := "127.0.0.1"
			if mayReachBeyondLoopback(got) {
				widest = "0.0.0.0"
			}
			keyless := webWithoutAuth(widest, got)
			explicit := recorded.NoAuthOverride != nil && *recorded.NoAuthOverride
			if keyless && widest != "127.0.0.1" && (!served || !explicit) {
				t.Fatalf("%s %+v of %+v reaches past loopback without sign-in", name, got, recorded)
			}
			if served && explicit && !keyless {
				t.Fatalf("%s %+v dropped a no-sign-in choice made for a wider listener", name, got)
			}
			if name == "relaunch" {
				continue
			}
			want := recorded.Options
			want.NoAuthOverride, got.NoAuthOverride = nil, nil
			if !sameListener(got, want) {
				t.Fatalf("replacement %+v of %+v, want %+v", got, recorded, want)
			}
		}
	})
}

// The gateway takes a replacement's port in place of a bind URL's port 0, and
// any free port on a fresh start.
func TestAReplacementListensOnTheRecordedPort(t *testing.T) {
	free, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	recorded := free.Addr().(*net.TCPAddr).Port
	_ = free.Close()
	bind, err := webui.ParseBindURL("http://127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	live := listenerConfig{bind: bind}
	for replace, want := range map[int]int{recorded: recorded, 0: 0} {
		listener, err := live.listen(t.Context(), "127.0.0.1", replace, "web")
		if err != nil {
			t.Fatal(err)
		}
		got := listener.Addr().(*net.TCPAddr).Port
		_ = listener.Close()
		if want != 0 && got != want || got == 0 {
			t.Fatalf("listened on %d for replacement port %d", got, replace)
		}
	}
}

func TestGatewayImageNamesAlbedoWeb(t *testing.T) {
	for target, want := range map[string]bool{
		"/usr/lib/albedo/bin/albedo-web":                          true,
		"/usr/lib/albedo/bin/albedo-web (deleted)":                true,
		"/nix/store/abc-albedo/bin/.albedo-web-wrapped":           true,
		"/nix/store/abc-albedo/bin/.albedo-web-wrapped (deleted)": true,
		"/usr/bin/python3.12":                                     false,
		"/usr/lib/albedo-web/bin/node":                            false,
	} {
		if gatewayImage(target) != want {
			t.Errorf("gatewayImage(%q) = %v, want %v", target, !want, want)
		}
	}
}

// serviceStub is a systemctl that records its calls, reports the loaded
// definition as changed until a daemon-reload when stale is set, and on start
// writes the manifest at $REPLACEMENT as the new gateway's.
func serviceStub(t *testing.T) (calls, replacement string) {
	t.Helper()
	dir := t.TempDir()
	calls, replacement = filepath.Join(dir, "calls"), filepath.Join(dir, "replacement.json")
	stub := filepath.Join(dir, "systemctl")
	script := `#!/bin/sh
echo "$*" >>"$CALLS"
case "$*" in
*UnitFileState*) echo enabled ;;
*NeedDaemonReload*)
  if [ -n "$STALE" ] && [ ! -f "$RELOADED" ]; then echo NeedDaemonReload=yes; else echo NeedDaemonReload=no; fi
  echo LoadState=loaded ;;
*LoadState*)
  echo LoadState=loaded
  echo "FragmentPath=$XDG_CONFIG_HOME/systemd/user/$3"
  echo "Environment=ALBEDO_HOME=${LOADED_HOME:-$ALBEDO_HOME}" ;;
*daemon-reload*) [ -n "$STALE" ] && touch "$RELOADED" ;;
*" start "*) [ -f "$REPLACEMENT" ] && cp "$REPLACEMENT" "$ALBEDO_HOME/web.json" ;;
esac
exit 0
`
	testutil.WriteExecutable(t, stub, script)
	// The bus answers with the loaded ExecStart as JSON. $LOADED_PROGRAM names
	// the program of a definition that starts another one.
	bus := filepath.Join(dir, "busctl")
	answers := `#!/bin/sh
case "$*" in
*GetUnit*) echo '{"type":"o","data":["/org/freedesktop/systemd1/unit/web"]}' ;;
*ExecStart*) printf '{"type":"a(sasbttttuii)","data":[["%s",["%s","web","--foreground"],false,0,0,0,0,0,0,0]]}\n' "${LOADED_PROGRAM:-$PROGRAM}" "${LOADED_PROGRAM:-$PROGRAM}" ;;
esac
exit 0
`
	testutil.WriteExecutable(t, bus, answers)
	t.Setenv("ALBEDO_BUSCTL", bus)
	t.Setenv("LOADED_PROGRAM", "")
	program, err := loginservice.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("ALBEDO_SYSTEMCTL", stub)
	t.Setenv("CALLS", calls)
	t.Setenv("REPLACEMENT", replacement)
	t.Setenv("RELOADED", filepath.Join(dir, "reloaded"))
	t.Setenv("PROGRAM", program)
	t.Setenv("STALE", "")
	t.Setenv("LOADED_HOME", "")
	return calls, replacement
}

// albedo web install after an update that changed only the web files
// restarts a service gateway that serves another directory than the refreshed
// definition names, and reports a restart that brought back the old
// directory instead of claiming success.
func TestInstallRestartsAServiceServingOtherWebFiles(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the systemctl stub stands in for systemd")
	}
	for _, test := range []struct {
		name                 string
		recordedNew, backNew bool
		restarted, fails     bool
	}{
		{name: "old files, restart serves new", backNew: true, restarted: true},
		{name: "old files, restart serves old", restarted: true, fails: true},
		{name: "new files", recordedNew: true, backNew: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			upgradeHome(t)
			calls, replacement := serviceStub(t)
			unit, err := loginservice.FindWeb(config.HomeDir())
			if err != nil {
				t.Fatal(err)
			}
			if err = unit.Install(t.Context(), "--no-open", "--port", "4317"); err != nil {
				t.Fatal(err)
			}
			serviceCalls(t, calls)
			current, previous := os.Getenv("ALBEDO_WEB_DIST"), t.TempDir()
			dist := func(fresh bool) string {
				if fresh {
					return current
				}
				return previous
			}
			old := startFakeGateway(t)
			record := old.record(webui.Options{Port: 4317}, thisBuild, "127.0.0.1")
			record.Mode, record.WebDist = webui.LaunchService, dist(test.recordedNew)
			writeGateway(t, webui.ManifestPath(), record)
			next := startFakeGateway(t)
			comesBack := next.record(webui.Options{Port: 4317}, thisBuild, "127.0.0.1")
			comesBack.Mode, comesBack.WebDist = webui.LaunchService, dist(test.backNew)
			writeGateway(t, replacement, comesBack)
			streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
			err = ExecuteComponent(t.Context(), WebRoot, []string{"install"}, Dependencies{}, streams)
			if (err != nil) != test.fails {
				t.Fatalf("returned %v, want failure %v", err, test.fails)
			}
			log := serviceCalls(t, calls)
			stop := slices.Index(log, "--user stop "+unit.Name())
			start := slices.Index(log, "--user start "+unit.Name())
			if test.restarted != (stop >= 0 && start > stop) {
				t.Fatalf("restarted %v, want %v; calls:\n%s", stop >= 0 && start > stop, test.restarted, strings.Join(log, "\n"))
			}
		})
	}
}

// A CLI registration controls only the definition the service manager loaded
// for this home. When the manager has loaded another home's gateway under the
// same name, the commands that stop, restart or refresh the service refuse
// before asking the manager to do anything.
func TestAnotherHomesLoadedUnitIsNotControlled(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the systemctl stub stands in for systemd")
	}
	for _, args := range [][]string{{"--stop"}, {"--new-link", "--no-open"}, {"install"}, {"uninstall"}} {
		t.Run(args[0], func(t *testing.T) {
			upgradeHome(t)
			calls, _ := serviceStub(t)
			unit, err := loginservice.FindWeb(config.HomeDir())
			if err != nil {
				t.Fatal(err)
			}
			if err = unit.Install(t.Context(), "--no-open", "--port", "4317"); err != nil {
				t.Fatal(err)
			}
			serviceCalls(t, calls)
			t.Setenv("LOADED_HOME", t.TempDir())
			streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
			if err := ExecuteComponent(t.Context(), WebRoot, args, Dependencies{}, streams); err == nil {
				t.Fatal("controlled another home's loaded unit")
			}
			for _, call := range serviceCalls(t, calls) {
				if fields := strings.Fields(call); len(fields) > 1 && fields[1] != "show" {
					t.Fatalf("asked the manager to %q", call)
				}
			}
		})
	}
}

func serviceCalls(t *testing.T, path string) []string {
	t.Helper()
	log, err := testutil.ReadOptional(path)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		t.Fatal(err)
	}
	_ = os.Remove(path)
	return strings.Split(strings.TrimSpace(string(log)), "\n")
}

// A CLI login service starts this installation, so a restart through the
// service manager brings up this build. albedo web and the install refresh
// restart it (stop, then start); a gateway of this build keeps running. When
// the manager still holds an older definition, albedo web reloads it before
// the restart, and a restart that still brings up another build is reported
// and not repeated.
func TestAServiceGatewayFromAnotherBuildIsRestarted(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the systemctl stub stands in for systemd")
	}
	entries := map[string][]string{
		"albedo web": {"--no-open"},
		"install":    {"install"},
	}
	for name, args := range entries {
		for _, test := range []struct {
			recorded, comesBack string
			staleDefinition     bool
			otherProgram        bool
			restarted, fails    bool
		}{
			// The loaded definition starts a program whose path only begins
			// like this installation's.
			{recorded: "older-build", comesBack: thisBuild, otherProgram: true},
			{recorded: "", comesBack: thisBuild, restarted: true},
			{recorded: "older-build", comesBack: thisBuild, staleDefinition: true, restarted: true},
			{recorded: "older-build", comesBack: "older-build", restarted: true, fails: true},
			{recorded: thisBuild, comesBack: thisBuild},
		} {
			t.Run(fmt.Sprintf("%s/recorded %s/comes back %s/other program %v", name, test.recorded, test.comesBack, test.otherProgram), func(t *testing.T) {
				upgradeHome(t)
				calls, replacement := serviceStub(t)
				unit, err := loginservice.FindWeb(config.HomeDir())
				if err != nil {
					t.Fatal(err)
				}
				if err = unit.Install(t.Context(), "--no-open", "--port", "4317"); err != nil {
					t.Fatal(err)
				}
				serviceCalls(t, calls)
				if test.staleDefinition {
					t.Setenv("STALE", "1")
				}
				if test.otherProgram {
					if name == "install" {
						t.Skip("install reloads the definition it just wrote")
					}
					t.Setenv("LOADED_PROGRAM", os.Getenv("PROGRAM")+" ; argv[]="+os.Getenv("PROGRAM"))
				}
				old := startFakeGateway(t)
				record := old.record(webui.Options{Port: 4317}, test.recorded, "127.0.0.1")
				record.Mode = webui.LaunchService
				writeGateway(t, webui.ManifestPath(), record)
				next := startFakeGateway(t)
				comesBack := next.record(webui.Options{Port: 4317}, test.comesBack, "127.0.0.1")
				comesBack.Mode = webui.LaunchService
				writeGateway(t, replacement, comesBack)
				deps := Dependencies{Application: &app.Service{Connect: func(context.Context) (*daemon.Connection, error) { return &daemon.Connection{}, nil }}}
				streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
				err = ExecuteComponent(t.Context(), WebRoot, args, deps, streams)
				if (err != nil) != test.fails {
					t.Fatalf("returned %v, want failure %v", err, test.fails)
				}
				log := serviceCalls(t, calls)
				stop := slices.Index(log, "--user stop "+unit.Name())
				start := slices.Index(log, "--user start "+unit.Name())
				if test.restarted != (stop >= 0 && start > stop) {
					t.Fatalf("restarted %v, want %v; calls:\n%s", stop >= 0 && start > stop, test.restarted, strings.Join(log, "\n"))
				}
				// A gateway left running is never stopped, even without a start
				// after it. The stub leaves the fake gateway up on stop, so the
				// attach that follows would not notice.
				if !test.restarted && stop >= 0 {
					t.Fatalf("stopped a service it should leave running; calls:\n%s", strings.Join(log, "\n"))
				}
				if test.staleDefinition && name == "albedo web" {
					if reload := slices.Index(log, "--user daemon-reload"); reload < 0 || reload > stop {
						t.Fatalf("restarted without reloading the changed definition; calls:\n%s", strings.Join(log, "\n"))
					}
				}
				if !test.fails {
					return
				}
				// The same restart is not tried again.
				if err = ExecuteComponent(t.Context(), WebRoot, args, deps, streams); err != nil && name == "albedo web" {
					t.Fatal(err)
				}
				if again := serviceCalls(t, calls); slices.Contains(again, "--user stop "+unit.Name()) {
					t.Fatalf("restarted the old build again; calls:\n%s", strings.Join(again, "\n"))
				}
			})
		}
	}
}

// The gateway closes every connection when a stop request ends it, so the
// acknowledgement must reach the CLI first. A lost one makes the CLI report a
// failed stop for a gateway that has already gone. The race showed about once
// in 2,000 stops, so the loop runs more than that, each through the
// production wiring: the stop callback cancels the context that closes the
// HTTP server.
func TestAStopRequestIsAcknowledgedBeforeTheGatewayCloses(t *testing.T) {
	const stops = 3000
	for range stops {
		listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		ctx, shutdown := context.WithCancel(t.Context())
		identity := &webui.Identity{Secret: webui.NewGatewaySecret(), PID: os.Getpid(), Stop: shutdown}
		served := make(chan error, 1)
		go func() { served <- serveGateway(ctx, listener, identity) }()
		manifest := webui.Manifest{URL: "http://" + listener.Addr().String(), PID: os.Getpid(), Secret: identity.Secret}
		if err := webui.RequestStop(manifest); err != nil {
			shutdown()
			t.Fatalf("a stop the gateway accepted returned %v", err)
		}
		select {
		case err := <-served:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(10 * time.Second):
			t.Fatal("the gateway did not stop")
		}
	}
}

// A web registration another tool declared (home-manager, nix-darwin) belongs
// to that tool: install, uninstall and --save refuse it without rewriting the
// definition or asking the service manager to change anything.
func TestDeclaredWebRegistrationCannotBeReplacedByCLI(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the systemctl stub stands in for systemd")
	}
	upgradeHome(t)
	userHome := t.TempDir()
	t.Setenv("HOME", userHome)
	t.Setenv("ALBEDO_HOME", filepath.Join(userHome, ".albedo"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(userHome, ".config"))
	calls, _ := serviceStub(t)
	declared := filepath.Join(userHome, ".config", "systemd", "user", "albedo-web.service")
	if err := os.MkdirAll(filepath.Dir(declared), 0o700); err != nil {
		t.Fatal(err)
	}
	const original = "externally declared"
	if err := os.WriteFile(declared, []byte(original), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{{"install"}, {"uninstall"}, {"--save"}} {
		streams := Streams{In: strings.NewReader(""), Out: io.Discard, Err: io.Discard}
		if err := ExecuteComponent(t.Context(), WebRoot, args, Dependencies{}, streams); err == nil {
			t.Fatalf("%v replaced the declared registration", args)
		}
	}
	if data := testutil.ReadFile(t, declared); string(data) != original {
		t.Fatalf("declared registration changed: %q", data)
	}
	for _, call := range serviceCalls(t, calls) {
		if fields := strings.Fields(call); len(fields) > 1 && fields[1] != "show" {
			t.Fatalf("asked the manager to %q", call)
		}
	}
	if entries, err := os.ReadDir(filepath.Dir(declared)); err != nil || len(entries) != 1 {
		t.Fatalf("a CLI registration appeared beside the declared one: %v %v", entries, err)
	}
}

// albedo web install restarts a running service gateway only when the gateway
// serves differently from the refreshed definition. A missed difference leaves
// the old listener running (a new --port has no effect until a restart); a
// false one restarts a gateway that already serves the request, and fails the
// check that the replacement serves it when port 0 was asked for. The
// comparison is pure, so it is checked here over generated options.

func TestGatewayDiffersOnTheListeningPort(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		host := rapid.SampledFrom([]string{"", "127.0.0.1", "0.0.0.0"}).Draw(t, "host")
		bindPort := rapid.SampledFrom([]string{"", "0", "4317", "5000"}).Draw(t, "bind port")
		requested := webui.Options{Port: rapid.SampledFrom([]int{0, 4317, 5000, 6000}).Draw(t, "port")}
		if host != "" {
			requested.BindURL = "http://" + host
			if bindPort != "" {
				requested.BindURL += ":" + bindPort
			}
		}
		requested.Local = host == "" && rapid.Bool().Draw(t, "local")
		// A gateway started from the request records the port it bound: the
		// bind URL's port when it has one, else --port, and any free port for 0.
		free := rapid.SampledFrom([]int{4317, 5000, 6000, 41234}).Draw(t, "free port")
		bound := requested.Port
		if host != "" && bindPort != "" {
			bound, _ = strconv.Atoi(bindPort)
		}
		if bound == 0 {
			bound = free
		}
		serving := requested
		serving.Port = bound
		if gatewayDiffers(requested, serving) {
			t.Fatalf("%+v differs from the gateway it starts, %+v", requested, serving)
		}
		// Another port through the flag the request uses must restart it.
		other := rapid.SampledFrom([]int{4317, 5000, 6000}).Filter(func(port int) bool { return port != bound }).Draw(t, "other port")
		moved := requested
		if host != "" && bindPort != "" {
			moved.BindURL = "http://" + host + ":" + strconv.Itoa(other)
		} else {
			moved.Port = other
		}
		if !gatewayDiffers(moved, serving) {
			t.Fatalf("%+v matches a gateway on port %d", moved, bound)
		}
	})
}

// A detached start that never becomes ready ends its own child, through the
// child's process handle, and returns once the child is reaped.
func TestAFailedStartStopsItsChild(t *testing.T) {
	shell, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("no shell")
	}
	directory := t.TempDir()
	stopped := filepath.Join(directory, "stopped")
	armed := filepath.Join(directory, "armed")
	script := `trap 'echo stopped > "$0"; exit 0' TERM; : > "$1"; while :; do sleep 0.05; done`
	// The start waits for readiness until its context ends. Ending it stands
	// in for webGrace, once the child can catch the signal: a loaded host can
	// take longer to start the shell than any fixed wait.
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	neverReady := func(int) bool {
		if _, err := os.Stat(armed); err == nil {
			cancel()
		}
		return false
	}
	finished := make(chan error, 1)
	go func() {
		finished <- startExecutable(ctx, shell, []string{"-c", script, stopped, armed}, nil, filepath.Join(directory, "log"), neverReady)
	}()
	select {
	case err := <-finished:
		if err == nil {
			t.Fatal("a start that never became ready succeeded")
		}
	case <-time.After(20 * time.Second):
		t.Fatal("the failed start did not return")
	}
	if data := testutil.ReadFile(t, stopped); string(data) != "stopped\n" {
		t.Fatalf("the child was not asked to stop: %q", data)
	}
}
