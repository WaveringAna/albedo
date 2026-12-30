package meshcmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path"
	"regexp"
	"slices"
	"strings"

	"github.com/spf13/cobra"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/mesh"
	"albedo/cli/internal/terminalclient/chrome"
)

var remoteName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$`)

func handoff(local *app.Service) *cobra.Command {
	req := protocol.MeshGitHandoffRequest{Remote: new(string), Repo: new(string)}
	var asJSON bool
	cmd := &cobra.Command{
		Use: "handoff <session>", Short: "preview a Git checkpoint or push it and move the session",
		Long: `Preview unpushed commits and changed paths in the session's Git worktree root.
With --push, publish HEAD (including unpushed commits) plus the working copies
of the exact files named by --path. Omit --path for HEAD alone. The target
checks out the commit in a new worktree before the session and its same-workspace
descendants move. Review the checklist before finishing on this machine.`,
		Example: `  albedo handoff fdf9c339
  albedo handoff fdf9c339 --push STATUS_ID --path src/main.go --to laptop --repo /src/app --cwd /src/review --branch albedo/review`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			if !remoteName.MatchString(*req.Remote) {
				return errors.New("--remote must be a configured Git remote name, not a URL")
			}
			if cmd.Flags().Changed("push") {
				if err := validatePush(req); err != nil {
					return err
				}
			}
			ctx := cmd.Context()
			conn, id, err := local.SessionTarget(ctx, args[0])
			if err != nil {
				return err
			}
			status, err := daemon.GitStatus(ctx, conn, id, *req.Remote)
			if err != nil {
				return err
			}
			if req.StatusID == "" {
				return preview(cmd.OutOrStdout(), status, asJSON)
			}
			if status.StatusID != req.StatusID || status.Remote != *req.Remote {
				return errors.New("working tree changed; preview again without --push")
			}
			req.Head, req.Session, req.Consent = status.Head, id, true
			return pushAndMove(ctx, cmd.OutOrStdout(), conn, req, asJSON)
		},
	}
	cmd.PersistentFlags().BoolVar(&asJSON, "json", false, "print the result as JSON")
	flags := cmd.Flags()
	flags.StringVar(req.Remote, "remote", "origin", "configured Git remote name")
	flags.StringVar(&req.Target, "to", "", "paired destination machine name or ID")
	flags.StringVar(req.Repo, "repo", "", "absolute path to an existing repository on the destination")
	flags.StringVar(&req.Cwd, "cwd", "", "new worktree path under an existing directory on the destination")
	flags.StringVar(&req.Branch, "branch", "", "new remote branch under albedo/")
	flags.StringArrayVar(&req.Paths, "path", []string{}, "include this repository-relative file (repeat for more)")
	flags.StringVar(&req.StatusID, "push", "", "approve this preview's status ID, push and start the move")
	cmd.AddCommand(
		preparedMove(local, &asJSON),
		transfer(local, "status", "show move progress or its checklist", &asJSON),
		transfer(local, "finish", "disarm listed local bindings and finish a move", &asJSON),
	)
	return cmd
}

func validatePush(req protocol.MeshGitHandoffRequest) error {
	if req.StatusID == "" || req.Target == "" {
		return errors.New("supply --push STATUS_ID and --to MACHINE")
	}
	if !path.IsAbs(req.Cwd) || !path.IsAbs(*req.Repo) {
		return errors.New("supply absolute target paths for --repo and --cwd")
	}
	if !strings.HasPrefix(req.Branch, "albedo/") || len(req.Branch) <= len("albedo/") {
		return errors.New("supply --branch albedo/NAME for a new branch")
	}
	return nil
}

func preview(out io.Writer, status protocol.MeshGitStatus, asJSON bool) error {
	if asJSON {
		return json.NewEncoder(out).Encode(status)
	}
	_, _ = fmt.Fprintf(out, "%q at %s, %d unpushed to %s\n", status.Cwd, status.Head, status.Unpushed, status.Remote)
	for _, file := range status.Dirty {
		_, _ = fmt.Fprintf(out, "changed   %q\n", file)
	}
	for _, file := range status.Untracked {
		_, _ = fmt.Fprintf(out, "untracked %q\n", file)
	}
	_, _ = fmt.Fprintln(out, "No push yet. HEAD includes all unpushed commits. Add --path FILE for each working copy change to include.")
	_, err := fmt.Fprintln(out, "To push and move: --push", status.StatusID, "--to MACHINE --repo /repo --cwd /new --branch albedo/NAME")
	return err
}

func pushAndMove(ctx context.Context, out io.Writer, conn *daemon.Connection, req protocol.MeshGitHandoffRequest, asJSON bool) error {
	git, err := daemon.GitHandoff(ctx, conn, req)
	if err != nil {
		return fmt.Errorf("checkpoint for %q on %q; move not started: %w", req.Branch, req.Target, err)
	}
	if !mesh.ValidID(git.Target) || git.Cwd != path.Clean(req.Cwd) {
		return errors.New("unexpected checkout path or machine; verify the worktree, move not started")
	}
	if git.Branch != req.Branch || git.Remote != *req.Remote {
		return errors.New("unexpected checkpoint destination; verify the remote branch and worktree, move not started")
	}
	target := "iroh://" + git.Target + git.Cwd
	completed := fmt.Sprintf("pushed %s to %s/%s and checked out at %q", git.Commit, git.Remote, git.Branch, target)
	move, err := beginMove(ctx, conn, req.Session, target, nil)
	if err != nil {
		return fmt.Errorf("%s; %w", completed, err)
	}
	if !asJSON {
		_, _ = fmt.Fprintln(out, completed)
	}
	return reportMove(out, move, &git, asJSON)
}

func preparedMove(local *app.Service, asJSON *bool) *cobra.Command {
	var profiles map[string]string
	cmd := &cobra.Command{
		Use: "move <session> iroh://<machine-id>/path", Short: "move to an already prepared worktree without another push",
		Args: cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			rest, ok := strings.CutPrefix(args[1], "iroh://")
			machine, _, hasPath := strings.Cut(rest, "/")
			if !ok || !hasPath || !mesh.ValidID(machine) {
				return errors.New("use the prepared iroh:// destination with a full machine ID")
			}
			ctx := cmd.Context()
			conn, id, err := local.SessionTarget(ctx, args[0])
			if err != nil {
				return err
			}
			move, err := beginMove(ctx, conn, id, args[1], profiles)
			if err != nil {
				return err
			}
			return reportMove(cmd.OutOrStdout(), move, nil, *asJSON)
		},
	}
	cmd.Flags().StringToStringVar(&profiles, "profile", nil, "choose a target profile with SESSION_ID=PROFILE (repeat for more)")
	return cmd
}

func beginMove(ctx context.Context, conn *daemon.Connection, id, target string, profiles map[string]string) (daemon.Move, error) {
	check, err := daemon.PreflightTransfer(ctx, conn, id, target)
	if err != nil {
		return daemon.Move{}, fmt.Errorf("move preflight failed: %w", err)
	}
	if err = checkProfiles(check, profiles); err != nil {
		return daemon.Move{}, fmt.Errorf("%w; after resolving, use albedo handoff move %s %q", err, id, target)
	}
	transferID, err := daemon.NewID()
	if err != nil {
		return daemon.Move{}, err
	}
	move, err := daemon.MoveToDaemon(ctx, conn, id, transferID, target, profiles)
	if err != nil {
		return move, fmt.Errorf("check albedo handoff status %s: %w", transferID, err)
	}
	return move, nil
}

func checkProfiles(check daemon.TransferPreflight, profiles map[string]string) error {
	if !check.Available {
		return fmt.Errorf("move unavailable: %s", chrome.SingleLine(chrome.Text(check.Reason)))
	}
	picks := 0
	for _, fit := range check.RunsThere {
		if fit.Ok || len(fit.Alternatives) == 0 {
			continue
		}
		if !slices.Contains(fit.Alternatives, profiles[fit.SessionID]) {
			return fmt.Errorf("supply --profile %s=PROFILE, choosing from %q", fit.SessionID, fit.Alternatives)
		}
		picks++
	}
	if len(profiles) != picks {
		return errors.New("only supply --profile for sessions needing a target profile")
	}
	return nil
}

func transfer(local *app.Service, op, short string, asJSON *bool) *cobra.Command {
	return &cobra.Command{Use: op + " <transfer-id>", Short: short, Args: cobra.ExactArgs(1), RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		conn, err := local.Connect(ctx)
		if err != nil {
			return err
		}
		action := daemon.GetTransfer
		if op == "finish" {
			action = daemon.FinishTransfer
		}
		move, err := action(ctx, conn, args[0])
		if err != nil {
			return err
		}
		if err := reportMove(cmd.OutOrStdout(), move, nil, *asJSON); err != nil {
			return err
		}
		if op == "finish" && move.State != "active" {
			return errors.New("move has not finished; review the checklist")
		}
		return nil
	}}
}

func reportMove(out io.Writer, move daemon.Move, git *protocol.MeshGitHandoff, asJSON bool) error {
	if asJSON {
		var result any = move
		if git != nil {
			result = struct {
				*protocol.MeshGitHandoff

				Move daemon.Move `json:"move"`
			}{git, move}
		}
		if err := json.NewEncoder(out).Encode(result); err != nil {
			return err
		}
	} else {
		printMove(out, move)
	}
	if move.State == "failed" {
		reason := ""
		if move.Error != nil {
			reason = move.Error.Detail
		}
		return fmt.Errorf("move %s failed: %s", move.ID, chrome.SingleLine(reason))
	}
	return nil
}

func printMove(out io.Writer, move daemon.Move) {
	_, _ = fmt.Fprintf(out, "move %s: %s to %q %s\n", move.ID, move.State, move.Target, chrome.SingleLine(chrome.Text(move.Reason)))
	for _, lost := range move.Lost {
		_, _ = fmt.Fprintln(out, "not restored:", chrome.SingleLine(lost))
	}
	switch move.State {
	case "checklist":
		_, _ = fmt.Fprintln(out, "Live on the target. This copy still runs until finish disarms these local bindings:")
		for _, b := range move.Bindings {
			_, _ = fmt.Fprintln(out, chrome.SingleLine(strings.Join([]string{b.Kind, b.Label, b.Detail, b.Status, chrome.Text(b.Error)}, " ")))
			if b.OldURL != nil {
				_, _ = fmt.Fprintf(out, "  %q -> %q\n", *b.OldURL, chrome.Text(b.NewURL))
			}
		}
		_, _ = fmt.Fprintln(out, "After review: albedo handoff finish", move.ID)
	case "active", "failed":
	default:
		_, _ = fmt.Fprintln(out, "Check progress: albedo handoff status", move.ID)
	}
}
