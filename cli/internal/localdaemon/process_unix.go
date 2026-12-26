//go:build unix

package localdaemon

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"albedo/cli/internal/platform/config"
)

// detach starts the daemon in its own session so closing the launching
// terminal (SIGHUP to its process group) does not take the daemon down.
func detach(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}

// passFileLimit gives the daemon the open-file limit this process runs with.
// Go raises its own soft limit at startup but starts children with the
// original one, 256 on macOS: too few for a daemon holding client
// connections, kernels and databases. Setting the limit explicitly, even to
// the value it already has, makes every later child inherit it.
func passFileLimit() {
	var limit syscall.Rlimit
	if syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit) == nil {
		_ = syscall.Setrlimit(syscall.RLIMIT_NOFILE, &limit)
	}
}

// SQLite's unix VFS locks the 512 bytes at this offset of a database file.
const sqliteLockOffset = 0x40000000

// ownsHome reports whether pid holds the exclusive SQLite lock the daemon
// keeps on home's daemon.lock. The OS drops that lock when its holder dies,
// so a process that reuses the pid never holds it. A lock that cannot be
// read, or whose holder is in another pid namespace (pid 0), counts as held.
func ownsHome(home string, pid int) bool {
	owner, held := homeLockOwner(home)
	return held && (owner == 0 || owner == pid)
}

// recordedDaemonGone reports whether the daemon a record names has exited: no
// process has its pid and nothing holds the home's lock. A live daemon in
// another pid namespace still holds the lock.
func recordedDaemonGone(home string, pid int) bool {
	return errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) && !HomeHeld(home)
}

func HomeHeld(home string) bool {
	_, held := homeLockOwner(home)
	return held
}

// An unknown owner (0) counts as held when the lock cannot be inspected or
// its holder lives in another PID namespace.
func homeLockOwner(home string) (int, bool) {
	file, err := os.OpenInRoot(home, "daemon.lock")
	if errors.Is(err, os.ErrNotExist) {
		return 0, false
	}
	if err != nil {
		return 0, true
	}
	defer func() { _ = file.Close() }()
	lock := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: io.SeekStart, Start: sqliteLockOffset, Len: 512}
	if syscall.FcntlFlock(file.Fd(), syscall.F_GETLK, &lock) != nil {
		return 0, true
	}
	return int(lock.Pid), lock.Type != syscall.F_UNLCK
}

func tryLauncherLock(file *os.File) (bool, error) {
	err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
	if errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN) {
		return false, nil
	}
	return err == nil, err
}

// endpointGone reports whether the daemon refused the connection or closed it
// under the probe, as a draining daemon does: mid-write (EPIPE), or a keep-alive
// it closed under a retried probe, which net/http reports with its unexported
// errServerClosedIdle, recognisable only by its text.
func endpointGone(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.EPIPE) || errors.Is(err, io.EOF) ||
		err != nil && strings.Contains(err.Error(), "http: server closed idle connection")
}

// PrepareDaemonLog rotates service output before exec, preserving terminal output.
func PrepareDaemonLog(home string) error {
	root, err := os.OpenRoot(home)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	info, err := root.Stat("daemon.log")
	_ = root.Close()
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var outputs []int
	for _, stream := range []*os.File{os.Stdout, os.Stderr} {
		inherited, statErr := stream.Stat()
		if statErr == nil && os.SameFile(info, inherited) {
			outputs = append(outputs, int(stream.Fd()))
		}
	}
	if len(outputs) == 0 {
		return nil
	}
	file, err := openDaemonLog(home)
	if err != nil {
		return err
	}
	defer func() { _ = file.Close() }()
	for _, fd := range outputs {
		if err := redirect(int(file.Fd()), fd); err != nil {
			return err
		}
	}
	return nil
}

func lockDaemonLog(home string) (*os.File, error) {
	root, err := os.OpenRoot(home)
	if err != nil {
		return nil, err
	}
	file, err := config.OpenShared(root, "daemon-log.lock", os.O_RDWR)
	_ = root.Close()
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX); err != nil {
		_ = file.Close()
		return nil, err
	}
	return file, nil
}

func ValidateServiceLauncher(options LocalOptions) error {
	selected := os.Getenv("ALBEDO_DAEMON")
	if selected == "" {
		return errors.New("daemon services require ALBEDO_DAEMON pointing to a packaged exec launcher")
	}
	if os.Getenv("ALBEDO_APPIMAGE_DAEMON") != "" || os.Getenv("APPIMAGE") != "" {
		return errors.New("AppImage daemon services are not supported")
	}
	if options.ProjectRoot != "" {
		candidate, _ := filepath.EvalSymlinks(selected)
		checkout, _ := filepath.EvalSymlinks(filepath.Join(options.ProjectRoot, "apps/albedo/priv/bin/albedo-daemon"))
		if candidate != "" && candidate == checkout {
			return errors.New("checkout gleam launchers are not supported by daemon services")
		}
	}
	return nil
}

func Serve(ctx context.Context, options LocalOptions) error {
	if err := ValidateServiceLauncher(options); err != nil {
		return err
	}
	cmd, err := LocalCommand(ctx, options)
	if err != nil {
		return err
	}
	environment := make([]string, 0, len(cmd.Env))
	for _, entry := range cmd.Env {
		key, _, _ := strings.Cut(entry, "=")
		if key == "ALBEDO_PARENT_PID" || strings.HasPrefix(key, "ALBEDO_STANDBY") {
			continue
		}
		environment = append(environment, entry)
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	passFileLimit()
	//nolint:gosec // G204: execs validated daemon launcher executable
	return syscall.Exec(cmd.Path, cmd.Args, environment)
}

// A standby answers within this long or the launch goes cold.
const standbySilence = 50 * time.Millisecond

// standbyBase is the per-user directory standbys advertise in, created 0700,
// or "" when standbys are off or the directory is not this user's alone. The
// mode is the access check: only this user (or root) can reach a socket in it.
func standbyBase() string {
	if os.Getenv("ALBEDO_STANDBY") == "0" {
		return ""
	}
	base := os.Getenv("ALBEDO_STANDBY_DIR")
	if base == "" {
		if runtime := os.Getenv("XDG_RUNTIME_DIR"); runtime != "" {
			base = filepath.Join(runtime, "albedo-standby")
		} else {
			base = filepath.Join(os.TempDir(), "albedo-standby-"+strconv.Itoa(os.Getuid()))
		}
	}
	//nolint:gosec // G703: creates per-user standby directory configured via env/runtime dir
	if err := os.Mkdir(base, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return ""
	}
	//nolint:gosec // G703: validates ownership and mode of per-user standby directory
	info, err := os.Lstat(base)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0o077 != 0 {
		return ""
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); !ok || int(stat.Uid) != os.Getuid() {
		return ""
	}
	return base
}

// runtimeDigest is the build seal of the application a daemon executable runs:
// a packaged wrapper's <package>/lib/albedo/albedo, a test snapshot's
// <dir>/albedo, or the app around <app>/priv/bin. Unsealed builds have none.
func runtimeDigest(options LocalOptions) string {
	executable, err := RuntimeExecutable(options.ProjectRoot)
	if err != nil {
		return ""
	}
	resolved, err := filepath.EvalSymlinks(executable)
	if err != nil {
		return ""
	}
	dir := filepath.Dir(resolved)
	for _, app := range []string{filepath.Join(dir, "..", "lib", "albedo", "albedo"), filepath.Join(dir, "albedo"), filepath.Dir(filepath.Dir(dir))} {
		if digest := SealedBuildDigest(app); digest != "" {
			return digest
		}
	}
	return ""
}

type standbyRecord struct {
	Digest string `json:"digest"`
	Socket string `json:"socket"`
	Pid    int    `json:"pid"`
}

// liveStandby reads the record a standby of this build wrote and reports
// whether its process still runs.
func liveStandby(base, digest string) (standbyRecord, bool) {
	var record standbyRecord
	root, err := os.OpenRoot(base)
	if err != nil {
		return record, false
	}
	data, err := root.ReadFile(digest[:16] + ".json")
	_ = root.Close()
	if err != nil || json.Unmarshal(data, &record) != nil || record.Digest != digest || record.Pid <= 0 {
		return record, false
	}
	err = syscall.Kill(record.Pid, 0)
	return record, err == nil || errors.Is(err, syscall.EPERM)
}

func environment(entries []string) map[string]string {
	values := make(map[string]string, len(entries))
	for _, entry := range entries {
		if key, value, ok := strings.Cut(entry, "="); ok {
			values[key] = value
		}
	}
	return values
}

// handOver gives the home this command would boot to a standby of the same
// build: the environment, working directory and log descriptor the command
// would have started with. It reports false, and nothing has started, when no
// standby answers in time or one refuses. A taken handover reports the
// daemon's exit on the returned channel.
func handOver(ctx context.Context, options LocalOptions, cmd *exec.Cmd, log *os.File) (*net.UnixConn, <-chan error, bool) {
	digest := runtimeDigest(options)
	if digest == "" {
		return nil, nil, false
	}
	base := standbyBase()
	if base == "" {
		return nil, nil, false
	}
	record, alive := liveStandby(base, digest)
	if !alive {
		return nil, nil, false
	}
	dialer := net.Dialer{Timeout: standbySilence}
	dialed, err := dialer.DialContext(ctx, "unix", record.Socket)
	if err != nil {
		return nil, nil, false
	}
	conn, ok := dialed.(*net.UnixConn)
	if !ok {
		_ = dialed.Close()
		return nil, nil, false
	}
	if !offer(conn, cmd, digest, log) {
		_ = conn.Close()
		return nil, nil, false
	}
	exited := make(chan error, 1)
	go func() {
		output, _ := io.ReadAll(io.LimitReader(conn, 64))
		status := -1
		if code, ok := strings.CutPrefix(strings.TrimSpace(string(output)), "exit "); ok {
			if parsed, err := strconv.Atoi(code); err == nil {
				status = parsed
			}
		}
		exited <- &standbyExitError{status: status}
	}()
	return conn, exited, true
}

func offer(conn *net.UnixConn, cmd *exec.Cmd, digest string, log *os.File) bool {
	cwd := cmd.Dir
	if cwd == "" {
		var err error
		if cwd, err = os.Getwd(); err != nil {
			return false
		}
	}
	var limit syscall.Rlimit
	if syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit) != nil {
		return false
	}
	request, err := json.Marshal(map[string]any{
		"digest": digest, "max_fds": limit.Cur, "cwd": cwd, "env": environment(cmd.Env),
	})
	if err != nil {
		return false
	}
	requestBytes := len(request)
	if requestBytes > math.MaxUint32 {
		return false
	}
	message := binary.BigEndian.AppendUint32(nil, uint32(requestBytes))
	message = append(message, request...)
	if conn.SetDeadline(time.Now().Add(standbySilence)) != nil {
		return false
	}
	// A stream socket may take only part of the message with the descriptor.
	sent, _, err := conn.WriteMsgUnix(message, syscall.UnixRights(int(log.Fd())), nil)
	if err != nil {
		return false
	}
	if _, err := conn.Write(message[sent:]); err != nil {
		return false
	}
	answer := make([]byte, 0, 128)
	buffer := make([]byte, 128)
	for !bytes.Contains(answer, []byte("\n")) && len(answer) < 4096 {
		n, err := conn.Read(buffer)
		if err != nil {
			return false
		}
		answer = append(answer, buffer[:n]...)
	}
	if string(answer) != "ok\n" {
		return false
	}
	if _, err := conn.Write([]byte("go\n")); err != nil {
		return false
	}
	return conn.SetDeadline(time.Time{}) == nil
}

// startStandby starts one detached standby for this build unless one runs.
// Its stdout and stderr are a pipe it reads itself (fd 3) and relays to the
// log of whichever daemon it becomes.
func startStandby(ctx context.Context, options LocalOptions) {
	cmd, err := LocalCommand(context.WithoutCancel(ctx), options)
	if err != nil {
		return
	}
	digest := runtimeDigest(options)
	if digest == "" {
		return
	}
	base := standbyBase()
	// Its socket, <base>/<16 hex>-<pid>.sock, must fit a sockaddr_un.
	if base == "" || len(base)+30 > 103 {
		return
	}
	if _, alive := liveStandby(base, digest); alive {
		return
	}
	env := make([]string, 0, len(cmd.Env)+2)
	for _, entry := range cmd.Env {
		if !strings.HasPrefix(entry, "ALBEDO_HOME=") {
			env = append(env, entry)
		}
	}
	launched, err := json.Marshal(environment(env))
	if err != nil {
		return
	}
	env = append(env, "ALBEDO_STANDBY_SERVE="+base, "ALBEDO_STANDBY_ENV="+string(launched))
	cmd.Env = env
	read, write, err := os.Pipe()
	if err != nil {
		return
	}
	defer func() { _ = read.Close() }()
	defer func() { _ = write.Close() }()
	cmd.Stdout, cmd.Stderr, cmd.ExtraFiles = write, write, []*os.File{read}
	detach(cmd)
	passFileLimit()
	if cmd.Start() == nil {
		go func() { _ = cmd.Wait() }()
	}
}
