package meshcmd

import (
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"

	"github.com/spf13/cobra"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
)

func replicate(local *app.Service) *cobra.Command {
	var stop, asJSON bool
	cmd := &cobra.Command{
		Use: "replicate <session> [machine...]", Short: "replace the machines that keep a read-only copy of a session",
		Long: `Share saved history, uploads and artifacts with the named machines. This replaces
the previous selection. Use --stop to clear it. Updates require a connection.
Read saved sessions while the owner is unreachable with albedo sessions --on OWNER.`,
		Args: cobra.MinimumNArgs(1), RunE: func(cmd *cobra.Command, args []string) error {
			if stop == (len(args) > 1) {
				return errors.New("name one or more machines or use --stop, not both")
			}
			ctx := cmd.Context()
			conn, id, err := local.SessionTarget(ctx, args[0])
			if err != nil {
				return err
			}
			policy, err := daemon.Replicate(ctx, conn, id, args[1:])
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			if asJSON {
				return json.NewEncoder(out).Encode(policy)
			}
			if len(policy.Peers) == 0 {
				_, err = fmt.Fprintln(out, "stopped replication of", policy.Session)
			} else {
				_, err = fmt.Fprintln(out, "offering a read-only copy of", policy.Session, "to", strings.Join(policy.Peers, ", "))
			}
			return err
		},
	}
	cmd.Flags().BoolVar(&stop, "stop", false, "stop offering copies of this session")
	cmd.Flags().BoolVar(&asJSON, "json", false, "print the saved replication policy as JSON")
	return cmd
}

type failoverRequest struct {
	Op           string            `json:"op"`
	Peers        []string          `json:"peers,omitempty"`
	Session      string            `json:"session,omitempty"`
	Targets      map[string]string `json:"targets,omitempty"`
	Revision     uint64            `json:"revision,omitempty"`
	Acknowledged bool              `json:"acknowledged,omitempty"`
}

func failover(local *app.Service) *cobra.Command {
	var standbys []string
	cmd := &cobra.Command{
		Use: "failover <session>", Short: "enable automatic failover for a session",
		Long: `Run albedo failover group on each of three paired machines first, naming the
other two. On the owner, use the full session ID and give each standby an
absolute workspace path. The destination must have the workspace files already.
The command prints the controller's JSON reply.`,
		Example: `  albedo failover SESSION_ID --standby laptop:/src/app --standby desk:/src/app`,
		Args:    cobra.ExactArgs(1), RunE: func(cmd *cobra.Command, args []string) error {
			if len(standbys) != 2 {
				return errors.New("supply --standby MACHINE:/absolute/path twice")
			}
			targets := make(map[string]string)
			for _, target := range standbys {
				host, cwd := daemon.SplitLocation(target)
				if host == "" || targets[host] != "" {
					return errors.New("choose two distinct standby machines with absolute workspace paths")
				}
				targets[host] = cwd
			}
			return controlFailover(cmd, local, failoverRequest{Op: "failover-enable", Session: args[0], Targets: targets})
		},
	}
	cmd.Flags().StringArrayVar(&standbys, "standby", nil, "standby machine and workspace path (repeat twice)")
	cmd.AddCommand(reconcile(local), &cobra.Command{
		Use: "group <machine> <machine>", Short: "configure this machine's fixed voting group with two peers", Args: cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			return controlFailover(cmd, local, failoverRequest{Op: "quorum-enable", Peers: args})
		},
	}, &cobra.Command{
		Use: "status <session>", Short: "show failover ownership and state as JSON", Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			return controlFailover(cmd, local, failoverRequest{Op: "failover-status", Session: args[0]})
		},
	})
	return cmd
}

func reconcile(local *app.Service) *cobra.Command {
	var revision string
	var confirmed bool
	cmd := &cobra.Command{
		Use: "reconcile <session>", Short: "checkpoint a busy session after reviewing its effects on the owner",
		Long: `Run only on the original busy owner. Use albedo failover status to get the
revision. Check what completed and settle any uncertain external effects first.
Do not confirm while work is unfinished. Reconciliation requests an idle
checkpoint. It does not recreate journal entries, rerun tools or discard work.`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			n, err := strconv.ParseUint(revision, 10, 64)
			if err != nil || n == 0 {
				return errors.New("supply --revision N from albedo failover status on the original busy owner")
			}
			if !confirmed {
				return errors.New("verify completion and settle any uncertain side effects before passing --confirm-effects")
			}
			return controlFailover(cmd, local, failoverRequest{
				Op: "failover-reconcile", Session: args[0], Revision: n, Acknowledged: confirmed,
			})
		},
	}
	cmd.Flags().StringVar(&revision, "revision", "", "exact busy revision reviewed by the operator")
	cmd.Flags().BoolVar(&confirmed, "confirm-effects", false, "confirm that completion and external effects were verified and settled")
	return cmd
}

func controlFailover(cmd *cobra.Command, local *app.Service, req failoverRequest) error {
	if req.Op != "quorum-enable" && !app.IsFullSessionID(req.Session) {
		return errors.New("failover requires a full session ID")
	}
	data, err := json.Marshal(req)
	if err != nil {
		return err
	}
	return writeControlResponse(cmd, local, data)
}
