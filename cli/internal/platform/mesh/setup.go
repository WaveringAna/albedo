// Package mesh speaks the private control protocol of this home's mesh supervisor.
package mesh

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
)

type Client struct{ Home string }

type Setup struct {
	Name  string `json:"name,omitempty"`
	Relay string `json:"relay,omitempty"`
}

var machineName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}$`)

func ValidID(id string) bool {
	return len(id) == 64 && strings.Trim(id, "0123456789abcdef") == ""
}

func (c Client) path(name string) string { return filepath.Join(c.Home, "mesh", name) }

func private(path string, dir bool) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || int(stat.Uid) != os.Geteuid() {
		return fmt.Errorf("%s is not owned by the current user", path)
	}
	if dir {
		if !info.IsDir() || info.Mode().Perm() != 0o700 {
			return fmt.Errorf("%s must be a private directory (0700)", path)
		}
	} else if !info.Mode().IsRegular() || info.Mode().Perm() != 0o600 {
		return fmt.Errorf("%s must be a private file (0600)", path)
	}
	return nil
}

func (c Client) Enabled() (bool, error) {
	if _, err := os.Lstat(c.path("enabled")); errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err := private(c.Home, true); err != nil {
		return false, err
	}
	if err := private(c.path(""), true); err != nil {
		return false, err
	}
	err := private(c.path("enabled"), false)
	return err == nil, err
}

func (c Client) RequireEnabled() error {
	enabled, err := c.Enabled()
	if err != nil {
		return err
	}
	if !enabled {
		return errors.New("mesh disabled; run albedo invite or albedo join first")
	}
	return nil
}

func (c Client) Enable(setup Setup) error {
	if setup.Name != "" && !machineName.MatchString(setup.Name) {
		return errors.New("--name requires 1 to 63 letters, digits, underscores or dashes, starting with a letter or digit")
	}
	if setup.Relay != "" && setup.Relay != "local" {
		return errors.New("--relay accepts local for loopback tests")
	}
	for _, dir := range []string{c.Home, c.path("")} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
		if err := private(dir, true); err != nil {
			return err
		}
	}
	// The daemon polls for the flag. Publish complete settings without replacing
	// another invocation's name or turning a loopback test into a public relay dial.
	file, err := os.CreateTemp(c.path(""), ".setup-")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(file.Name()) }()
	if err = errors.Join(json.NewEncoder(file).Encode(setup), file.Close()); err != nil {
		return err
	}
	flag := c.path("enabled")
	if err = os.Link(file.Name(), flag); !errors.Is(err, os.ErrExist) {
		return err
	}
	return c.checkSetup(setup)
}

func (c Client) checkSetup(setup Setup) error {
	if err := private(c.path("enabled"), false); err != nil {
		return err
	}
	if setup == (Setup{}) {
		return nil
	}
	root, err := os.OpenRoot(c.path(""))
	if err != nil {
		return err
	}
	defer func() { _ = root.Close() }()
	data, err := root.ReadFile("enabled")
	if err != nil {
		return err
	}
	var saved Setup
	if err = json.Unmarshal(data, &saved); err != nil {
		return err
	}
	if setup.Name != "" && setup.Name != saved.Name {
		return errors.New("--name can only be set on first mesh setup")
	}
	if setup.Relay != "" && setup.Relay != saved.Relay {
		return errors.New("--relay can only be set on first mesh setup")
	}
	return nil
}
