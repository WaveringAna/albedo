// Package localdaemon discovers and launches the daemon for a local home.
package localdaemon

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/component"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
)

const (
	pollInterval = 10 * time.Millisecond
	// daemon.json appears only at readiness, so a launched daemon is watched
	// closely: a missing file costs one failed open.
	launchPollInterval = 2 * time.Millisecond
	startupTimeout     = 30 * time.Second
	startupIdleTimeout = time.Minute
	startupLimit       = 5 * time.Minute
	// A ready daemon's owner observations may queue behind other work.
	discoveryProbeTimeout = 5 * time.Second
)

type DiscoveryKind int

const (
	Absent DiscoveryKind = iota
	Stale
	Running
	Stopping
)

type Discovery struct {
	Server   daemon.ServerInfo
	Snapshot daemon.ConnectionSnapshot
	Kind     DiscoveryKind
}

type LocalOptions struct {
	HomeDir     string
	ProjectRoot string
	UseServer   bool
}

type LocalErrorKind string

const (
	InvalidDiscovery     LocalErrorKind = "invalid_discovery"
	DiscoveryUnavailable LocalErrorKind = "discovery_unavailable"
	UnreachableDaemon    LocalErrorKind = "unreachable_daemon"
	UnhealthyDaemon      LocalErrorKind = "unhealthy_daemon"
	IncompatibleDaemon   LocalErrorKind = "incompatible_daemon"
	AuthenticationFailed LocalErrorKind = "authentication_failed"
	TargetChanged        LocalErrorKind = "target_changed"
	LauncherLockFailure  LocalErrorKind = "launcher_lock_failure"
	StartupFailed        LocalErrorKind = "startup_failed"
	HomeInUse            LocalErrorKind = "home_in_use"
)

type LocalError struct {
	Cause   error
	Kind    LocalErrorKind
	HomeDir string
}

func (e *LocalError) Error() string {
	return fmt.Sprintf("Albedo %s in %s: %v", strings.ReplaceAll(string(e.Kind), "_", " "), e.HomeDir, e.Cause)
}
func (e *LocalError) Unwrap() error { return e.Cause }

// Discover distinguishes missing and proven stale records from unsafe failures.
// A valid live endpoint is returned even when its API contract needs upgrading.
// A refused token or mismatched PID includes the attempted record so callers
// can recognize a dead daemon's record during startup. When the recorded
// daemon is gone, whatever else now answers its port proves nothing about the
// home, so the record is stale.
func Discover(ctx context.Context, homeDir string) (Discovery, error) {
	if err := ctx.Err(); err != nil {
		return Discovery{}, err
	}
	snapshot, exists, err := readDiscoverySnapshot(homeDir)
	if err != nil {
		return Discovery{}, err
	}
	if !exists {
		return Discovery{Kind: Absent}, nil
	}
	probeCtx, cancel := context.WithTimeout(ctx, discoveryProbeTimeout)
	connection := daemon.NewConnection(snapshot, nil)
	server, err := daemon.ProbeServer(probeCtx, connection)
	connection.HTTPClient().CloseIdleConnections()
	cancel()
	if err != nil {
		return classifyProbeError(ctx, homeDir, snapshot, err)
	}
	return verifyDiscoveredServer(homeDir, snapshot, server)
}

func readDiscoverySnapshot(homeDir string) (daemon.ConnectionSnapshot, bool, error) {
	fail := func(kind LocalErrorKind, cause error) (daemon.ConnectionSnapshot, bool, error) {
		return daemon.ConnectionSnapshot{}, false, &LocalError{Kind: kind, HomeDir: homeDir, Cause: cause}
	}
	file, err := os.OpenInRoot(homeDir, "daemon.json")
	if errors.Is(err, os.ErrNotExist) {
		return daemon.ConnectionSnapshot{}, false, nil
	}
	if err != nil {
		return fail(DiscoveryUnavailable, err)
	}
	defer func() { _ = file.Close() }()
	data, err := io.ReadAll(io.LimitReader(file, 64*1024+1))
	if err != nil {
		return fail(DiscoveryUnavailable, err)
	}
	if len(data) > 64*1024 {
		return fail(InvalidDiscovery, errors.New("daemon.json exceeds 64 KiB"))
	}
	var snapshot daemon.ConnectionSnapshot
	if err = json.Unmarshal(data, &snapshot); err != nil {
		return fail(InvalidDiscovery, err)
	}
	if snapshot.Pid <= 0 || snapshot.Port < 1 || snapshot.Port > 65535 || snapshot.Token == "" || snapshot.Version <= 0 {
		return fail(InvalidDiscovery, errors.New("daemon.json requires a positive PID, valid port, token and protocol version"))
	}
	return snapshot, true, nil
}

func classifyProbeError(ctx context.Context, homeDir string, snapshot daemon.ConnectionSnapshot, err error) (Discovery, error) {
	if ctx.Err() != nil {
		return Discovery{}, ctx.Err()
	}
	if endpointGone(err) || recordedDaemonGone(homeDir, snapshot.Pid) {
		return Discovery{Kind: Stale, Snapshot: snapshot}, nil
	}
	if api, ok := errors.AsType[*daemon.APIError](err); ok {
		if api.DaemonRestarting() {
			return Discovery{Kind: Stopping, Snapshot: snapshot}, nil
		}
		if api.StatusCode == http.StatusUnauthorized || api.StatusCode == http.StatusForbidden {
			return Discovery{Snapshot: snapshot}, &LocalError{Kind: AuthenticationFailed, HomeDir: homeDir, Cause: err}
		}
		if api.StatusCode == http.StatusNotFound && snapshot.Version != daemon.ProtocolVersion {
			return Discovery{}, &LocalError{Kind: IncompatibleDaemon, HomeDir: homeDir, Cause: &daemon.CompatibilityError{Version: snapshot.Version}}
		}
		return Discovery{Snapshot: snapshot}, &LocalError{Kind: UnhealthyDaemon, HomeDir: homeDir, Cause: err}
	}
	if _, ok := errors.AsType[*daemon.ProtocolError](err); ok {
		return Discovery{}, &LocalError{Kind: UnhealthyDaemon, HomeDir: homeDir, Cause: err}
	}
	return Discovery{}, &LocalError{Kind: UnreachableDaemon, HomeDir: homeDir, Cause: err}
}

func verifyDiscoveredServer(homeDir string, snapshot daemon.ConnectionSnapshot, server daemon.ServerInfo) (Discovery, error) {
	fail := func(kind LocalErrorKind, cause error) (Discovery, error) {
		return Discovery{}, &LocalError{Kind: kind, HomeDir: homeDir, Cause: cause}
	}
	if server.Protocol != snapshot.Version || (server.Build != "" && server.Build != snapshot.Build) ||
		(server.Digest != "" && snapshot.Digest != "" && server.Digest != snapshot.Digest) {
		return fail(InvalidDiscovery, errors.New("server identity does not match daemon.json"))
	}
	if server.Pid != 0 && server.Pid != snapshot.Pid {
		if recordedDaemonGone(homeDir, snapshot.Pid) {
			return Discovery{Kind: Stale, Snapshot: snapshot}, nil
		}
		return Discovery{Snapshot: snapshot}, &LocalError{
			Kind: InvalidDiscovery, HomeDir: homeDir,
			Cause: fmt.Errorf("daemon.json names pid %d but the daemon answering its port is pid %d", snapshot.Pid, server.Pid),
		}
	}
	if snapshot.InstanceID != "" && snapshot.InstanceID != server.InstanceID {
		return fail(InvalidDiscovery, errors.New("server identity does not match daemon.json"))
	}
	snapshot.InstanceID, snapshot.Digest = server.InstanceID, server.Digest
	discovery := Discovery{Kind: Running, Snapshot: snapshot, Server: server}
	err := daemon.CheckCompatible(server)
	if api, ok := errors.AsType[*daemon.APIError](err); ok && api.Code == "server_draining" {
		discovery.Kind = Stopping
		return discovery, nil
	}
	return discovery, err
}

// AttachOrLaunch attaches to a discovered daemon, replacing it if shutdown wins the race.
func AttachOrLaunch(ctx context.Context, options LocalOptions, snapshot daemon.ConnectionSnapshot) (*daemon.Connection, error) {
	connection, err := daemon.Attach(ctx, snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) {
		return Rediscover(ctx, options.HomeDir)
	})
	if err != nil && restartingEndpoint(err) {
		return Launch(ctx, options)
	}
	if err == nil {
		startStandby(ctx, options)
	}
	return connection, err
}

func restartingEndpoint(err error) bool {
	api, ok := errors.AsType[*daemon.APIError](err)
	return endpointGone(err) || ok && (api.DaemonRestarting() || api.Code == "server_draining")
}

// Rediscover waits for a verified replacement endpoint without starting one.
func Rediscover(ctx context.Context, homeDir string) (daemon.ConnectionSnapshot, error) {
	for range 20 {
		discovery, err := Discover(ctx, homeDir)
		if err == nil && discovery.Kind == Running {
			return discovery.Snapshot, nil
		}
		if err != nil {
			var local *LocalError
			if !errors.As(err, &local) || (local.Kind != UnreachableDaemon && local.Kind != UnhealthyDaemon) {
				return daemon.ConnectionSnapshot{}, err
			}
			var api *daemon.APIError
			if errors.As(err, &api) && !api.DaemonRestarting() {
				return daemon.ConnectionSnapshot{}, err
			}
			if _, ok := errors.AsType[*daemon.ProtocolError](err); ok {
				return daemon.ConnectionSnapshot{}, err
			}
		}
		timer := time.NewTimer(100 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return daemon.ConnectionSnapshot{}, ctx.Err()
		case <-timer.C:
		}
	}
	return daemon.ConnectionSnapshot{}, &LocalError{Kind: UnreachableDaemon, HomeDir: homeDir, Cause: errors.New("could not rediscover a ready daemon; check whether it is running")}
}

func resolveDaemonExecutable(path string) (string, error) {
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("ALBEDO_DAEMON must point to an executable using its full path: %q", path)
	}
	resolved, err := exec.LookPath(path)
	if err != nil {
		return "", fmt.Errorf("cannot run ALBEDO_DAEMON (%q): %w", path, err)
	}
	//nolint:gosec // G703: stats absolute executable path validated via exec.LookPath
	info, err := os.Stat(resolved)
	if err != nil {
		return "", err
	}
	if info.IsDir() {
		return "", fmt.Errorf("ALBEDO_DAEMON points to a directory (%q)", path)
	}
	return resolved, nil
}

// Local launch filters provider overrides; daemon bootstrap owns all defaults.
func daemonCommand(ctx context.Context, options LocalOptions) (*exec.Cmd, error) {
	return LocalCommand(context.WithoutCancel(ctx), options)
}

// LocalCommand selects the local daemon executable without launching its server.
func LocalCommand(ctx context.Context, options LocalOptions, args ...string) (*exec.Cmd, error) {
	var executable string
	var err error
	if options.UseServer {
		executable, err = component.Path("server")
		if err == nil {
			// Validate the selected runtime before a service or upgrade can be started.
			_, err = RuntimeExecutable(options.ProjectRoot)
		}
		args = append([]string{"--"}, args...)
	} else {
		executable, err = RuntimeExecutable(options.ProjectRoot)
	}
	if err != nil {
		return nil, err
	}
	//nolint:gosec // G204: launches validated local daemon or server executable
	cmd := exec.CommandContext(ctx, executable, args...)

	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		switch key {
		case "ALBEDO_API_KEY", "ALBEDO_MODEL", "ALBEDO_BASE_URL", "ALBEDO_PROTOCOL", "ALBEDO_HOME", "ALBEDO_STANDBY_SERVE", "ALBEDO_STANDBY_ENV":
		default:
			cmd.Env = append(cmd.Env, entry)
		}
	}
	cmd.Env = append(cmd.Env, "ALBEDO_HOME="+options.HomeDir)
	return cmd, nil
}

func RuntimeExecutable(projectRoot string) (string, error) {
	executable := os.Getenv("ALBEDO_DAEMON")
	if executable == "" {
		if projectRoot == "" {
			return "", errors.New("set ALBEDO_DAEMON to its full executable path or ALBEDO_ROOT to a source checkout")
		}
		root, err := filepath.Abs(projectRoot)
		if err != nil {
			return "", err
		}
		if _, err := exec.LookPath("gleam"); err != nil {
			return "", fmt.Errorf("the source daemon requires Gleam. Run nix develop from the checkout and try again. Details: %w", err)
		}
		executable = filepath.Join(root, "apps", "albedo", "priv", "bin", "albedo-daemon")
	}
	return resolveDaemonExecutable(executable)
}

func waitForPoll(ctx context.Context) error {
	timer := time.NewTimer(pollInterval)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

type startupProgress struct {
	lastProgress time.Time
	lastCheck    time.Time
	logInfo      os.FileInfo
	// now is the clock the stall budget reads; nil is the wall clock.
	now func() time.Time
	// status, when the caller asked for it, reads what the daemon logs into
	// a StartupStatus.
	status  *statusFollower
	logPath string
	logSize int64
	// logStart is the log's size when startup began.
	logStart int64
}

// followStatus reads what the log gained since the last check into the
// status, from the new log's start after a rotation.
func (progress *startupProgress) followStatus(rotated bool) {
	if progress.status == nil {
		return
	}
	if rotated {
		progress.status.rewind(progress.logStart)
	}
	progress.status.follow(progress.logPath, progress.logSize)
}

// reportTo has the checks report what the daemon logs from startup on to the
// caller of ctx.
func (progress *startupProgress) reportTo(ctx context.Context) {
	if ctx.Value(startupStatusKey{}) != nil {
		progress.status = &statusFollower{ctx: ctx, offset: min(progress.logStart, progress.logSize)}
	}
}

func (progress *startupProgress) clock() time.Time {
	if progress.now != nil {
		return progress.now()
	}
	return time.Now()
}

// startupScale divides the startup budgets. Only this package's tests raise it:
// a CLI under test must keep its real budgets even when the daemon's timers are
// scaled, or a slow boot on a busy machine reads as a stall.
var startupScale time.Duration = 1

func startupDelay(delay time.Duration) time.Duration {
	return max(time.Millisecond, delay/startupScale)
}

func watchStartup(home string, initialLogSize *int64) startupProgress {
	progress := startupProgress{logPath: filepath.Join(home, "daemon.log"), lastProgress: time.Now()}
	if info, err := os.Stat(progress.logPath); err == nil {
		progress.logSize = info.Size()
		progress.logInfo = info
	}
	progress.logStart = progress.logSize
	if initialLogSize != nil {
		// Count writes made between launching the daemon and starting the watch.
		progress.logSize = *initialLogSize
	}
	return progress
}

// LogStart marks the inode and size of home's daemon.log before a start.
// Take it before submitting the start, so a daemon that logs a refusal
// and exits before the start command returns still has its lines reported.
type LogStart struct {
	info os.FileInfo
	size int64
}

func MarkLogStart(home string) LogStart {
	progress := watchStartup(home, nil)
	return LogStart{info: progress.logInfo, size: progress.logSize}
}

// watchStartupFrom watches startup progress, reporting the log from mark on.
func watchStartupFrom(home string, mark LogStart) startupProgress {
	progress := watchStartup(home, nil)
	progress.logStart = min(mark.size, progress.logSize)
	if mark.info != nil && progress.logInfo != nil && !os.SameFile(mark.info, progress.logInfo) {
		progress.logStart = rotatedLogStart(progress.logPath)
	}
	return progress
}

// logSince is up to 4 KiB of the log written from offset on, trimmed.
func logSince(logPath string, offset int64) string {
	file, err := os.OpenInRoot(filepath.Dir(logPath), filepath.Base(logPath))
	if err != nil {
		return ""
	}
	defer func() { _ = file.Close() }()
	if _, err = file.Seek(offset, io.SeekStart); err != nil {
		return ""
	}
	output, _ := io.ReadAll(io.LimitReader(file, 4096))
	return strings.TrimSpace(string(output))
}

// refusal is the error for a service-managed daemon that refused its home
// with `status`, carrying what it logged since startup began, or nil for any
// other status. A restart cannot help, so the caller reports it as final.
func (progress *startupProgress) refusal(status int, home string) error {
	reason := loginservice.ExitReason(status)
	if reason == "" {
		return nil
	}
	message := fmt.Sprintf("daemon refused its home: %s (exit %d)", reason, status)
	if tail := logSince(progress.logPath, progress.logStart); tail != "" {
		message += ":\n" + tail
	}
	return &LocalError{Kind: StartupFailed, HomeDir: home, Cause: errors.New(message)}
}

func (progress *startupProgress) stalled() bool {
	now := progress.clock()
	if now.Sub(progress.lastCheck) < startupDelay(250*time.Millisecond) {
		return false
	}
	progress.lastCheck = now
	if info, err := os.Stat(progress.logPath); err == nil {
		rotated := progress.logInfo != nil && !os.SameFile(progress.logInfo, info)
		if rotated {
			progress.logStart = rotatedLogStart(progress.logPath)
			progress.lastProgress = progress.lastCheck
		}
		progress.logInfo = info
		if info.Size() > progress.logSize {
			progress.lastProgress = progress.lastCheck
		}
		progress.logSize = info.Size()
		progress.followStatus(rotated)
	}
	return now.Sub(progress.lastProgress) >= startupDelay(startupIdleTimeout)
}

func acquireLauncher(ctx context.Context, homeDir string) (*os.File, error) {
	// The launcher must create its lock directory before the daemon can start.
	if err := os.MkdirAll(homeDir, 0o700); err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(homeDir)
	if err != nil {
		return nil, err
	}
	file, err := config.OpenShared(root, "launcher.lock", os.O_RDWR)
	_ = root.Close()
	if err != nil {
		return nil, err
	}
	progress := watchStartup(homeDir, nil)
	for {
		if err := ctx.Err(); err != nil {
			_ = file.Close()
			return nil, err
		}
		acquired, err := tryLauncherLock(file)
		if err != nil {
			_ = file.Close()
			return nil, err
		}
		if acquired {
			return file, nil
		}
		if progress.stalled() {
			_ = file.Close()
			return nil, fmt.Errorf("launcher made no startup log progress for %s; check %s before retrying: %w", startupDelay(startupIdleTimeout), progress.logPath, context.DeadlineExceeded)
		}
		if err := waitForPoll(ctx); err != nil {
			_ = file.Close()
			return nil, err
		}
	}
}

// Launch serializes local startup without weakening the daemon's home lock.
func Launch(parent context.Context, options LocalOptions) (*daemon.Connection, error) {
	return launchLocal(parent, options, nil)
}

// Upgrade stops only the exact authenticated protocol 5 daemon approved by the caller.
func Upgrade(parent context.Context, options LocalOptions, approved daemon.ConnectionSnapshot) (*daemon.Connection, error) {
	return launchLocal(parent, options, &approved)
}

// launchLocal leaves a standby for the next launch behind every success.
func launchLocal(parent context.Context, options LocalOptions, approved *daemon.ConnectionSnapshot) (*daemon.Connection, error) {
	connection, err := launchHome(parent, options, approved)
	if err == nil {
		startStandby(parent, options)
	}
	return connection, err
}

func launchHome(parent context.Context, options LocalOptions, approved *daemon.ConnectionSnapshot) (*daemon.Connection, error) {
	lockCtx, cancelLock := context.WithTimeout(parent, startupDelay(startupLimit))
	defer cancelLock()
	if err := parent.Err(); err != nil {
		return nil, err
	}
	if options.HomeDir == "" {
		return nil, errors.New("local launch requires HomeDir")
	}
	home, err := filepath.Abs(options.HomeDir)
	if err != nil {
		return nil, err
	}
	options.HomeDir = home
	// Validate the replacement executable before taking any destructive action.
	cmd, err := daemonCommand(parent, options)
	if err != nil {
		return nil, err
	}
	lock, err := acquireLauncher(lockCtx, home)
	if err != nil {
		return nil, &LocalError{Kind: LauncherLockFailure, HomeDir: home, Cause: err}
	}
	defer func() { _ = lock.Close() }() // Closing releases the advisory lock; its inode persists.
	if err = checkDirectLaunch(lockCtx, home); err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(parent, startupDelay(startupTimeout))
	defer cancel()
	discovery, discoveryErr := Discover(ctx, home)
	var dead daemon.ConnectionSnapshot
	if approved == nil {
		var existing *daemon.Connection
		existing, dead, err = awaitHomeFreeOrAttach(ctx, home, discovery, discoveryErr)
		if err != nil || existing != nil {
			return existing, err
		}
	} else {
		if err = stopApprovedForUpgrade(ctx, home, *approved, discovery, discoveryErr); err != nil {
			return nil, err
		}
	}
	return startLocal(parent, cmd, options, dead)
}

func awaitHomeFreeOrAttach(ctx context.Context, home string, discovery Discovery, discoveryErr error) (*daemon.Connection, daemon.ConnectionSnapshot, error) {
	for {
		if discoveryErr != nil {
			return nil, daemon.ConnectionSnapshot{}, discoveryErr
		}
		if discovery.Kind == Running {
			connection, err := daemon.Attach(ctx, discovery.Snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) { return Rediscover(ctx, home) })
			if err == nil || !restartingEndpoint(err) {
				return connection, daemon.ConnectionSnapshot{}, err
			}
		} else if discovery.Kind == Absent || discovery.Kind == Stale && !ownsHome(home, discovery.Snapshot.Pid) {
			return nil, discovery.Snapshot, nil
		}
		if err := waitForPoll(ctx); err != nil {
			return nil, daemon.ConnectionSnapshot{}, &LocalError{
				Kind: HomeInUse, HomeDir: home,
				Cause: fmt.Errorf("previous daemon %d has not released its home; check %s: %w",
					discovery.Snapshot.Pid, filepath.Join(home, "daemon.log"), err),
			}
		}
		discovery, discoveryErr = Discover(ctx, home)
	}
}

func stopApprovedForUpgrade(ctx context.Context, home string, approved daemon.ConnectionSnapshot, discovery Discovery, discoveryErr error) error {
	var compatible *daemon.CompatibilityError
	if discoveryErr != nil && !errors.As(discoveryErr, &compatible) {
		return discoveryErr
	}
	if discovery.Kind != Running || discovery.Snapshot != approved {
		return &LocalError{Kind: TargetChanged, HomeDir: home, Cause: errors.New("the daemon changed after approval; review the current daemon before restarting")}
	}
	if discovery.Server.Protocol != daemon.ProtocolVersion {
		return &daemon.CompatibilityError{Version: discovery.Server.Protocol}
	}
	reportStartup(ctx, StartupStatus{Phase: "stopping the running daemon"})
	connection := daemon.NewConnection(discovery.Snapshot, nil)
	stopErr := daemon.StopDaemon(ctx, connection, false)
	connection.HTTPClient().CloseIdleConnections()
	if stopErr != nil {
		return stopErr
	}
	for ownsHome(home, discovery.Snapshot.Pid) {
		if err := waitForPoll(ctx); err != nil {
			return err
		}
	}
	current, err := Discover(ctx, home)
	if err != nil {
		return err
	}
	if current.Kind == Running {
		return &LocalError{Kind: TargetChanged, HomeDir: home, Cause: errors.New("another daemon started during shutdown")}
	}
	return nil
}

// startLocal waits for the daemon it started to publish a record. dead is the
// record a previous daemon left, which stays in daemon.json until the new one
// replaces it.
func startLocal(parent context.Context, cmd *exec.Cmd, options LocalOptions, dead daemon.ConnectionSnapshot) (*daemon.Connection, error) {
	ctx, cancel := context.WithTimeout(parent, startupDelay(startupLimit))
	defer cancel()
	logPath := filepath.Join(options.HomeDir, "daemon.log")
	logFile, err := openDaemonLog(options.HomeDir)
	if err != nil {
		return nil, err
	}
	logStart, _ := logFile.Seek(0, io.SeekEnd)
	cmd.Stdout, cmd.Stderr = logFile, logFile
	detach(cmd)
	passFileLimit()
	if err := ctx.Err(); err != nil {
		_ = logFile.Close()
		return nil, err
	}
	// A standby of this build becomes the daemon; anything else boots cold.
	handover, exited, warm := handOver(ctx, options, cmd, logFile)
	if warm {
		defer func() { _ = handover.Close() }()
	} else if err := cmd.Start(); err != nil {
		_ = logFile.Close()
		return nil, err
	}
	_ = logFile.Close()
	if !warm {
		started := make(chan error, 1)
		go func() { started <- cmd.Wait() }()
		exited = started
	}
	return awaitLocalStartup(ctx, parent, options, dead, logPath, logStart, exited)
}

func awaitLocalStartup(ctx, parent context.Context, options LocalOptions, dead daemon.ConnectionSnapshot, logPath string, logStart int64, exited <-chan error) (*daemon.Connection, error) {
	contended := false
	progress := watchStartup(options.HomeDir, &logStart)
	progress.reportTo(ctx)
	for {
		discovery, err := Discover(ctx, options.HomeDir)
		if err == nil && discovery.Kind == Running {
			return daemon.Attach(ctx, discovery.Snapshot, func(ctx context.Context) (daemon.ConnectionSnapshot, error) { return Rediscover(ctx, options.HomeDir) })
		}
		if err != nil && ctx.Err() == nil && !isTransientStartupError(err, discovery, dead) {
			return nil, err
		}
		select {
		case waitErr := <-exited:
			exited = nil
			if exitStatus(waitErr) == loginservice.ExitHomeInUse {
				contended = true
			} else {
				return nil, &LocalError{Kind: StartupFailed, HomeDir: options.HomeDir, Cause: startupExitError(waitErr, logPath, logStart, options.ProjectRoot)}
			}
		case <-ctx.Done():
			if parent.Err() != nil {
				return nil, parent.Err()
			}
			return nil, startupWaitError(options.HomeDir, logPath, contended, "did not finish within "+startupDelay(startupLimit).String())
		case <-time.After(launchPollInterval):
			if progress.stalled() {
				return nil, startupWaitError(options.HomeDir, logPath, contended, "made no log progress for "+startupDelay(startupIdleTimeout).String())
			}
		}
	}
}

func isTransientStartupError(err error, discovery Discovery, dead daemon.ConnectionSnapshot) bool {
	if local, ok := errors.AsType[*LocalError](err); ok {
		if local.Kind == UnreachableDaemon {
			return true
		}
		// The replacement or its webhook intake may already hold the dead
		// daemon's port before the replacement publishes its own record.
		if (local.Kind == AuthenticationFailed || local.Kind == InvalidDiscovery || local.Kind == UnhealthyDaemon) &&
			dead.Pid != 0 && discovery.Snapshot == dead {
			return true
		}
	}
	api, ok := errors.AsType[*daemon.APIError](err)
	return ok && api.DaemonRestarting()
}

// standbyExitError is a handed-over daemon's end, as its handover socket reports it.
type standbyExitError struct{ status int }

func (e *standbyExitError) Error() string {
	if e.status < 0 {
		return "daemon closed its handover connection"
	}
	return fmt.Sprintf("exit status %d", e.status)
}

// exitStatus is a launched daemon's exit status, or -1 when it is unknown.
func exitStatus(err error) int {
	if exit, ok := errors.AsType[*exec.ExitError](err); ok {
		return exit.ExitCode()
	}
	if exit, ok := errors.AsType[*standbyExitError](err); ok {
		return exit.status
	}
	return -1
}

func startupWaitError(home, logPath string, contended bool, reason string) error {
	if contended {
		return &LocalError{Kind: HomeInUse, HomeDir: home, Cause: fmt.Errorf("home is held by another daemon or maintenance command; wait for it to finish and retry: %w", context.DeadlineExceeded)}
	}
	return &LocalError{Kind: StartupFailed, HomeDir: home, Cause: fmt.Errorf("daemon startup %s; the process was left running; check %s before retrying: %w", reason, logPath, context.DeadlineExceeded)}
}

func startupExitError(waitErr error, logPath string, logStart int64, projectRoot string) error {
	message := "daemon stopped before it finished starting"
	if tail := logSince(logPath, logStart); tail != "" {
		message += ":\n" + tail
	}
	if projectRoot != "" {
		message += fmt.Sprintf("\nsource checkout: %s; check ALBEDO_ROOT", projectRoot)
	}
	if waitErr != nil {
		return fmt.Errorf("%s: %w", message, waitErr)
	}
	return errors.New(message)
}

// SealedBuildDigest returns the lowercase SHA-256 digest of a sealed daemon
// application, or an empty string if its seal is missing or malformed.
func SealedBuildDigest(appDir string) string {
	const hexLength = sha256.Size * 2
	file, err := os.DirFS(appDir).Open(".build-digest-v2")
	if err != nil {
		return ""
	}
	defer func() { _ = file.Close() }()
	data, err := io.ReadAll(io.LimitReader(file, hexLength+2))
	if err != nil || len(data) != hexLength+1 || data[hexLength] != '\n' {
		return ""
	}
	digest := string(data[:hexLength])
	if strings.Trim(digest, "0123456789abcdef") != "" {
		return ""
	}
	return digest
}
