package config

import (
	"os"
	"sync"
	"testing"
)

// Starters that create one lock at the same moment all open it. A plain
// O_CREATE open fails here on macOS with "no such file or directory".
func TestOpenSharedSurvivesConcurrentCreation(t *testing.T) {
	for range 200 {
		root, err := os.OpenRoot(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		start := make(chan struct{})
		var openers sync.WaitGroup
		for range 8 {
			openers.Go(func() {
				<-start
				file, err := OpenShared(root, "shared.lock", os.O_RDWR)
				if err != nil {
					t.Error(err)
					return
				}
				_ = file.Close()
			})
		}
		close(start)
		openers.Wait()
		_ = root.Close()
	}
}
