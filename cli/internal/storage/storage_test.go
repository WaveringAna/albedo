// Storage pruning must never delete a live session snapshot or unapproved files;
// the age and database checks are local safety boundaries that a daemon E2E cannot force.
package storage

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil"
)

func TestStoragePreviewAndOfflinePrune(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	setup := `import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
c.execute('CREATE TABLE sessions(id TEXT,pinned_context BLOB)')
c.execute('CREATE TABLE transcript(session TEXT,payload BLOB)')
c.execute('CREATE TABLE images(data TEXT)')
c.execute('CREATE TABLE cells(id TEXT,session TEXT,source TEXT,payload BLOB)')
c.execute('CREATE TABLE cell_traces(id TEXT,payload BLOB)')
c.execute('INSERT INTO sessions VALUES(?,?)',('live',b'abc'))
c.execute('INSERT INTO transcript VALUES(?,?)',('live',b'abcd'))
c.execute('INSERT INTO images VALUES(?)',('abcd',))
c.execute('INSERT INTO cells VALUES(?,?,?,?)',('cell','live','hello',b'xyz'))
c.execute('INSERT INTO cell_traces VALUES(?,?)',('cell',b'trace'))
c.execute('CREATE TABLE reclaim(data BLOB)')
c.execute('INSERT INTO reclaim VALUES(zeroblob(262144))')
c.execute('DELETE FROM reclaim')
c.commit()
c.close()`
	if out, err := testutil.Command(t.Context(), "python3", "-c", setup, filepath.Join(home, "albedo.sqlite")).CombinedOutput(); err != nil {
		t.Fatalf("setup SQLite: %v %s", err, out)
	}
	if err := os.Mkdir(filepath.Join(home, "kernels"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(home, "backups"), 0o700); err != nil {
		t.Fatal(err)
	}
	live := filepath.Join(home, "kernels", "live.state")
	orphan := filepath.Join(home, "kernels", "orphan.state")
	recent := filepath.Join(home, "kernels", "recent.state")
	backup := filepath.Join(home, "backups", "albedo-before-image-store-1.sqlite")
	protected := filepath.Join(home, "backups", "albedo-before-image-store-2.sqlite")
	unrelated := filepath.Join(home, "backups", "personal.sqlite")
	// Startup's copies before breaking migrations are backups too; a crash's
	// partial copy is not.
	breaking := filepath.Join(home, "backups", "albedo-before-breaking-1.sqlite")
	recentBreaking := filepath.Join(home, "backups", "albedo-before-breaking-2.sqlite")
	partial := filepath.Join(home, "backups", "albedo-before-breaking-3.sqlite.partial")
	for _, path := range []string{live, orphan, recent, backup, protected, unrelated, breaking, recentBreaking, partial} {
		if err := os.WriteFile(path, []byte("data"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, path := range []string{recent, protected, recentBreaking} {
		now := storageTestTime()
		if err := os.Chtimes(path, now, now); err != nil {
			t.Fatal(err)
		}
	}
	old := storageTestTime().Add(-31 * 24 * time.Hour)
	for _, path := range []string{live, orphan, backup, unrelated, breaking, partial} {
		if err := os.Chtimes(path, old, old); err != nil {
			t.Fatal(err)
		}
	}
	p, reportErr := testService(home).OfflineReport(t.Context())
	if reportErr != nil {
		t.Fatal(reportErr)
	}
	if len(p.DB.Sessions) != 1 || p.DB.Sessions[0].Bytes != 20 || p.DB.Images != 4 {
		t.Fatalf("unexpected storage estimates: %+v", p.DB)
	}
	if len(p.OldKernels) != 1 || p.OldKernels[0].Path != orphan || len(p.OldBackups) != 2 || p.OldBackups[0].Path != breaking || p.OldBackups[1].Path != backup || p.RecentBackupCount != 2 || p.RecentBackups != 8 || p.DB.FreePages == 0 {
		t.Fatalf("unsafe candidates or missing free pages: %+v", p)
	}
	service := testService(home)
	if _, err := os.Stat(orphan); err != nil {
		t.Fatalf("preview deleted snapshot: %v", err)
	}
	if _, err := service.PlanCleanup(t.Context(), CleanupOptions{All: true, Backups: true}); err == nil {
		t.Fatal("ambiguous --all accepted")
	}
	for _, path := range []string{live, orphan, recent, backup, protected, unrelated} {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("refused cleanup changed %s: %v", path, err)
		}
	}
	plan, planErr := service.PlanCleanup(t.Context(), CleanupOptions{All: true})
	if planErr != nil {
		t.Fatal(planErr)
	}
	if _, err := service.ApplyCleanup(t.Context(), plan); err != nil {
		t.Fatal(err)
	}
	helper, err := testService(home).startMaintenance(t.Context(), nil)
	if err != nil {
		t.Fatalf("vacuum retained ownership: %v", err)
	}
	helper.close()
	for _, path := range []string{orphan, backup, breaking} {
		if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("should remove %s: %v", path, err)
		}
	}
	for _, path := range []string{live, recent, protected, unrelated, recentBreaking, partial} {
		if _, err := os.Stat(path); err != nil {
			t.Errorf("should retain %s: %v", path, err)
		}
	}
	if after, err := testService(home).OfflineReport(t.Context()); err != nil || len(after.DB.Sessions) != 1 || after.Database >= p.Database || after.DB.FreePages != 0 {
		t.Fatalf("--all did not safely reclaim SQLite pages: %+v, %v", after, err)
	}
}

func TestStorageRequiresDatabaseForOrphanCleanup(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	if _, err := testService(home).PlanCleanup(t.Context(), CleanupOptions{OldKernels: true}); err == nil {
		t.Fatalf("unsafe cleanup without database: %v", err)
	}
	if _, err := testService(home).PlanCleanup(t.Context(), CleanupOptions{Sessions: []string{"../sessions/escape"}}); err == nil {
		t.Fatal("accepted non-session ID")
	}
}

func TestStorageRefusesSymlinkDirectory(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	outside := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(home, "kernels")); err != nil {
		t.Skipf("symlinks unavailable: %v", err)
	}
	if _, err := testService(home).OfflineReport(t.Context()); err == nil {
		t.Fatal("followed symlinked kernel directory")
	}
}

func storageTestTime() time.Time { return time.Unix(1_750_000_000, 0) }

func testService(home string) *Service {
	return &Service{Command: testCommand, Home: home, Now: storageTestTime, Running: func() (bool, error) { return false, nil }, DeleteSessions: func(context.Context, []string) error { panic("offline test attempted session deletion") }}
}

// Candidate races occur during the confirmation wait. Force them locally so
// their timing does not depend on a real daemon, terminal, or filesystem clock.
func TestCleanupRevalidatesBeforeAnyDeletion(t *testing.T) {
	t.Parallel()
	for _, change := range []string{"daemon started", "candidate added", "same-size replacement", "symlink replacement"} {
		t.Run(change, func(t *testing.T) {
			t.Parallel()
			home := t.TempDir()
			backups := filepath.Join(home, "backups")
			if err := os.Mkdir(backups, 0o700); err != nil {
				t.Fatal(err)
			}
			approved := filepath.Join(backups, "albedo-before-image-store-1.sqlite")
			untouched := filepath.Join(backups, "albedo-before-image-store-2.sqlite")
			old := storageTestTime().Add(-31 * 24 * time.Hour)
			for _, file := range []string{approved, untouched} {
				if err := os.WriteFile(file, []byte("data"), 0o600); err != nil {
					t.Fatal(err)
				}
				if err := os.Chtimes(file, old, old); err != nil {
					t.Fatal(err)
				}
			}
			service := testService(home)
			plan, planErr := service.PlanCleanup(t.Context(), CleanupOptions{Backups: true})
			if planErr != nil {
				t.Fatal(planErr)
			}
			switch change {
			case "daemon started":
				service.Running = func() (bool, error) { return true, nil }
			case "candidate added":
				file := filepath.Join(backups, "albedo-before-image-store-3.sqlite")
				if err := os.WriteFile(file, []byte("data"), 0o600); err != nil {
					t.Fatal(err)
				}
				if err := os.Chtimes(file, old, old); err != nil {
					t.Fatal(err)
				}
			case "same-size replacement":
				replacement := filepath.Join(home, "replacement")
				if err := os.WriteFile(replacement, []byte("data"), 0o600); err != nil {
					t.Fatal(err)
				}
				if err := os.Chtimes(replacement, old, old); err != nil {
					t.Fatal(err)
				}
				if err := os.Rename(replacement, approved); err != nil {
					t.Fatal(err)
				}
			case "symlink replacement":
				if err := os.Remove(approved); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(untouched, approved); err != nil {
					t.Fatal(err)
				}
			}
			_, applyErr := service.ApplyCleanup(t.Context(), plan)
			if applyErr == nil {
				t.Fatal("cleanup accepted changed state")
			}
			helper, err := testService(home).startMaintenance(t.Context(), nil)
			if err != nil {
				t.Fatalf("revalidation failure retained ownership: %v", err)
			}
			helper.close()
			if _, err := os.Stat(untouched); err != nil {
				t.Fatalf("cleanup partially deleted candidates: %v", err)
			}
		})
	}
}

// Session deletion must use daemon authority even when its reported files are
// inaccessible to this client. Local mutation plans still revalidate locally.
func TestSessionDeletionPlanNeverInspectsDaemonReportedPaths(t *testing.T) {
	t.Parallel()
	id := strings.Repeat("a", 32)
	home := filepath.Join(t.TempDir(), "not-local-storage")
	if err := os.WriteFile(home, []byte("cannot inspect as a home"), 0o600); err != nil {
		t.Fatal(err)
	}
	deleted := false
	service := testService(home)
	service.OnlineReport = func(context.Context) (*daemon.StorageReport, error) {
		return &daemon.StorageReport{
			DB:         daemon.StorageDatabase{Sessions: []daemon.StorageSession{{ID: id, Bytes: 7}}},
			OldKernels: []daemon.StorageFile{{Path: "/not-accessible/daemon/orphan.state", Bytes: 5}},
		}, nil
	}
	service.DeleteSessions = func(ctx context.Context, ids []string) error {
		deleted = slices.Equal(ids, []string{id})
		return nil
	}
	plan, err := service.PlanCleanup(t.Context(), CleanupOptions{Sessions: []string{id}})
	if err != nil {
		t.Fatal(err)
	}
	if got := plan.Preview(); len(got.DB.Sessions) != 1 || got.DB.Sessions[0].Bytes != 7 {
		t.Fatalf("lost authoritative preview: %+v", got)
	}
	if _, err := service.ApplyCleanup(t.Context(), plan); err != nil || !deleted {
		t.Fatalf("session deletion was not delegated: %v", err)
	}
	service.OnlineReport = func(context.Context) (*daemon.StorageReport, error) {
		//nolint:nilnil // OnlineReport returns (nil, nil) when no daemon is running
		return nil, nil
	}
	if _, err := service.PlanCleanup(t.Context(), CleanupOptions{Sessions: []string{id}}); err == nil || !strings.Contains(err.Error(), "running daemon") {
		t.Fatalf("missing daemon not actionable: %v", err)
	}
}

func TestKernelCleanupRefusesDatabaseLostAfterPreview(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	database := filepath.Join(home, "albedo.sqlite")
	setup := `import sqlite3,sys
with sqlite3.connect(sys.argv[1]) as db:
    db.executescript("CREATE TABLE sessions(id TEXT, pinned_context TEXT); CREATE TABLE transcript(session TEXT,payload BLOB);")
`
	if out, err := testutil.Command(t.Context(), "python3", "-c", setup, database).CombinedOutput(); err != nil {
		t.Fatalf("setup database: %v %s", err, out)
	}
	kernels := filepath.Join(home, "kernels")
	if err := os.Mkdir(kernels, 0o700); err != nil {
		t.Fatal(err)
	}
	candidate := filepath.Join(kernels, "orphan.state")
	if err := os.WriteFile(candidate, []byte("retain"), 0o600); err != nil {
		t.Fatal(err)
	}
	old := storageTestTime().Add(-31 * 24 * time.Hour)
	if err := os.Chtimes(candidate, old, old); err != nil {
		t.Fatal(err)
	}
	service := testService(home)
	plan, planErr := service.PlanCleanup(t.Context(), CleanupOptions{OldKernels: true})
	if planErr != nil {
		t.Fatal(planErr)
	}
	if err := os.Remove(database); err != nil {
		t.Fatal(err)
	}
	if _, err := service.ApplyCleanup(t.Context(), plan); err == nil || !strings.Contains(err.Error(), "database disappeared") {
		t.Fatalf("missing database authorized kernel deletion: %v", err)
	}
	if content := testutil.ReadFile(t, candidate); string(content) != "retain" {
		t.Fatalf("kernel changed: %q", content)
	}
	helper, err := testService(home).startMaintenance(t.Context(), nil)
	if err != nil {
		t.Fatalf("refused cleanup retained ownership: %v", err)
	}
	helper.close()
}

func TestWorktreeUsageKeepsSeparateCheckoutsAndSkipsLinks(t *testing.T) {
	t.Parallel()
	service := Service{Home: t.TempDir()}
	root := filepath.Join(service.Home, "wt", "repo")
	for _, name := range []string{"one", "two"} {
		dir := filepath.Join(root, name, "nested")
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "data"), []byte(name), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(root, filepath.Join(root, "one", "link")); err != nil {
		t.Fatal(err)
	}
	got, err := service.WorktreeUsage(t.Context())
	if err != nil || !slices.Equal(got, []WorktreeSize{{"repo/one", 3}, {"repo/two", 3}}) {
		t.Fatalf("usage %v: %v", got, err)
	}
}
