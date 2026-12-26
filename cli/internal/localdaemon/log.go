package localdaemon

import (
	"bytes"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"albedo/cli/internal/platform/config"
)

// Rotate only between daemon lifetimes, so offsets taken during a run stay valid.
const (
	daemonLogLimit   = 32 << 20
	daemonLogArchive = 8 << 20
	daemonLogSeed    = 1 << 20
	logBoundary      = "\n--- daemon.log rotated: previous tail above; new daemon below ---\n"
)

func openDaemonLog(home string) (*os.File, error) {
	lock, err := lockDaemonLog(home)
	if err != nil {
		return nil, err
	}
	defer func() { _ = lock.Close() }()
	root, err := os.OpenRoot(home)
	if err != nil {
		return nil, err
	}
	defer func() { _ = root.Close() }()
	if err := rotateDaemonLogIfNeeded(root, home); err != nil {
		return nil, err
	}
	return config.OpenShared(root, "daemon.log", os.O_WRONLY|os.O_APPEND)
}

func rotateDaemonLogIfNeeded(root *os.Root, home string) error {
	existing, err := root.Open("daemon.log")
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer func() { _ = existing.Close() }()
	info, err := existing.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("daemon log is not a regular file: %s", filepath.Join(home, "daemon.log"))
	}
	if info.Size() <= daemonLogLimit {
		return nil
	}
	return rotateDaemonLog(root, existing, info.Size())
}

func rotateDaemonLog(root *os.Root, existing *os.File, size int64) error {
	// Replacing, not truncating, leaves older append descriptors usable.
	tail := make([]byte, daemonLogArchive)
	readCount, err := existing.ReadAt(tail, size-daemonLogArchive)
	if err != nil && !errors.Is(err, io.EOF) {
		return err
	}
	tail = completeLogTail(tail[:readCount])
	if err := replaceLog(root, "daemon.log.1", tail); err != nil {
		return err
	}
	seed := tail
	if len(seed) > daemonLogSeed {
		seed = completeLogTail(seed[len(seed)-daemonLogSeed:])
	}
	seed = append(seed, logBoundary...)
	return replaceLog(root, "daemon.log", seed)
}

func completeLogTail(tail []byte) []byte {
	if _, rest, found := bytes.Cut(tail, []byte{'\n'}); found {
		return rest
	}
	return nil
}

func replaceLog(root *os.Root, name string, data []byte) error {
	tempName := ".daemon-log-" + rand.Text()
	file, err := root.OpenFile(tempName, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer func() {
		_ = root.Remove(tempName)
	}()
	_, written := file.Write(data)
	closed := file.Close()
	if written != nil {
		return written
	}
	if closed != nil {
		return closed
	}
	return root.Rename(tempName, name)
}

// rotatedLogStart skips the copied tail after a startup rotated the log.
func rotatedLogStart(path string) int64 {
	file, err := os.OpenInRoot(filepath.Dir(path), filepath.Base(path))
	if err != nil {
		return 0
	}
	defer func() { _ = file.Close() }()
	data, _ := io.ReadAll(io.LimitReader(file, daemonLogSeed+int64(len(logBoundary))))
	if boundary := bytes.LastIndex(data, []byte(logBoundary)); boundary >= 0 {
		return int64(boundary + len(logBoundary))
	}
	return 0
}
