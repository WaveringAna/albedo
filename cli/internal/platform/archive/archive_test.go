package archive

import (
	"os"
	"path/filepath"
	"testing"
)

func TestPathResolvesWhatThePersonTyped(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	if path, exists, err := Path("~/trace.zip"); err != nil || exists || path != filepath.Join(home, "trace.zip") {
		t.Fatalf("~ path = %q %v %v", path, exists, err)
	}
	if err := os.WriteFile(filepath.Join(home, "old.zip"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, exists, err := Path(filepath.Join(home, "old.zip")); err != nil || !exists {
		t.Fatalf("existing = %v %v", exists, err)
	}
	for _, refused := range []string{"", home, filepath.Join(home, "missing", "trace.zip")} {
		if _, _, err := Path(refused); err == nil {
			t.Fatalf("accepted %q", refused)
		}
	}
}
