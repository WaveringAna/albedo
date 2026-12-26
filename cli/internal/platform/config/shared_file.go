package config

import (
	"errors"
	"os"
)

// createAttempts bounds OpenShared's retries. A file missing after this many
// is missing because its directory is gone.
const createAttempts = 10

// OpenShared opens a file in root that several processes create and share,
// such as a lock or a log, creating it when it is missing. When two processes
// create one file at the same moment, macOS can tell the loser that it does not
// exist. The file is there by then, so another attempt opens it.
func OpenShared(root *os.Root, name string, flag int) (*os.File, error) {
	for attempt := 1; ; attempt++ {
		file, err := root.OpenFile(name, os.O_CREATE|flag, 0o600)
		if err == nil || attempt == createAttempts || !errors.Is(err, os.ErrNotExist) {
			return file, err
		}
	}
}
