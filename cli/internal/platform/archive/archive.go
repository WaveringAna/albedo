// Package archive is the file side of saving a trace export: where the archive
// goes, what it must hold and how it takes its name.
package archive

import (
	"archive/zip"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

// ErrExists refuses to write over a file the caller did not agree to
// replace.
var ErrExists = errors.New("a file already exists at that path")

// entries are the files an export archive holds, and all it holds.
var entries = []string{"manifest.json", "redaction-report.json", "trace.jsonl"}

// Path resolves where the person asked an archive to go: ~ is their
// home, and a relative path is under the working directory. It reports
// whether a file is already there, and refuses a directory or a folder that
// does not exist.
func Path(input string) (string, bool, error) {
	path := strings.TrimSpace(input)
	if path == "" {
		return "", false, errors.New("choose where to save the archive")
	}
	if path == "~" || strings.HasPrefix(path, "~/") {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", false, err
		}
		path = filepath.Join(home, path[1:])
	}
	path, err := filepath.Abs(path)
	if err != nil {
		return "", false, err
	}
	if info, statErr := os.Stat(filepath.Dir(path)); statErr != nil || !info.IsDir() {
		return "", false, fmt.Errorf("no folder %s", filepath.Dir(path))
	}
	info, err := os.Lstat(path)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return path, false, nil
	case err != nil:
		return "", false, err
	case info.IsDir():
		return "", false, fmt.Errorf("%s is a folder; name the archive file", path)
	}
	return path, true, nil
}

// Place gives the checked file its name. Without replace a hard link
// takes the name only while it is free, so a file that appeared meanwhile
// is kept.
func Place(temporary, path string, replace bool) error {
	if replace {
		return os.Rename(temporary, path)
	}
	err := os.Link(temporary, path)
	if errors.Is(err, fs.ErrExist) {
		return ErrExists
	}
	if err != nil {
		return err
	}
	return os.Remove(temporary)
}

// Check is the archive's own check: a zip of exactly the entries an
// export has.
func Check(file *os.File, size int64) error {
	contents, err := zip.NewReader(file, size)
	if err != nil {
		return fmt.Errorf("the download is not a readable archive: %w", err)
	}
	var names []string
	for _, entry := range contents.File {
		names = append(names, entry.Name)
	}
	slices.Sort(names)
	if !slices.Equal(names, entries) {
		return fmt.Errorf("the archive holds %s, not %s", strings.Join(names, ", "), strings.Join(entries, ", "))
	}
	return nil
}
