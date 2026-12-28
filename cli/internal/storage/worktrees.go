package storage

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

type WorktreeSize struct {
	ID    string
	Bytes int64
}

// WorktreeUsage includes abandoned checkouts in usage, even though cleanup skips them.
func (s *Service) WorktreeUsage(ctx context.Context) ([]WorktreeSize, error) {
	root := filepath.Join(s.Home, "wt")
	var sizes []WorktreeSize
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			if path == root && errors.Is(err, os.ErrNotExist) {
				return nil
			}
			return err
		}
		if err = ctx.Err(); err != nil {
			return err
		}
		if path == root {
			return nil
		}
		rel := strings.TrimPrefix(path, root+string(filepath.Separator))
		depth := strings.Count(rel, string(filepath.Separator))
		if depth == 1 && d.IsDir() {
			sizes = append(sizes, WorktreeSize{ID: rel})
		}
		if depth >= 2 && d.Type().IsRegular() {
			info, err := d.Info()
			if err != nil {
				return err
			}
			sizes[len(sizes)-1].Bytes += info.Size()
		}
		return nil
	})
	return sizes, err
}

// WorktreeGC delegates eligibility and exclusive locking to the daemon helper.
func (s *Service) WorktreeGC(ctx context.Context, preview bool) (string, error) {
	mode := "apply"
	if preview {
		mode = "preview"
	}
	cmd, err := s.command(ctx, "storage", "worktrees", s.Home, mode)
	if err != nil {
		return "", err
	}
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("worktree cleanup: %w: %s", err, strings.TrimSpace(string(out)))
	}
	return string(out), nil
}
