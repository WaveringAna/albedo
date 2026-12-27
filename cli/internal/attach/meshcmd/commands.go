// Package meshcmd registers membership commands and connects to the machine selected by --on.
package meshcmd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/mesh"
)

func Add(root *cobra.Command, local *app.Service) {
	for _, spec := range []struct {
		use, short string
		args       cobra.PositionalArgs
	}{
		{"invite", "print a one-use invitation for a trusted machine", cobra.NoArgs},
		{"join [ticket]", "join a mesh with a ticket (default: read from stdin)", cobra.MaximumNArgs(1)},
		{"machines", "list paired machines and pending join codes", cobra.NoArgs},
		{"accept CODE", "trust a machine after comparing its join code", cobra.ExactArgs(1)},
		{"revoke NAME", "revoke a machine by name or ID", cobra.ExactArgs(1)},
	} {
		var setup *mesh.Setup
		var asJSON bool
		cmd := &cobra.Command{Use: spec.use, Short: spec.short, Args: spec.args}
		cmd.RunE = func(cmd *cobra.Command, args []string) error {
			return runMembership(cmd, local, args, setup, asJSON)
		}
		cmd.Flags().BoolVar(&asJSON, "json", false, "print the result as JSON")
		if cmd.Name() == "invite" || cmd.Name() == "join" {
			setup = &mesh.Setup{}
			cmd.Flags().StringVar(&setup.Name, "name", "", "this machine's name on first setup (default: hostname)")
			cmd.Flags().StringVar(&setup.Relay, "relay", "", "set to local on first setup for loopback tests without a relay")
		}
		root.AddCommand(cmd)
	}
	dev := &cobra.Command{Use: "mesh", Hidden: true}
	dev.AddCommand(&cobra.Command{Use: "request", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		return rawRequest(cmd, local)
	}})
	root.AddCommand(dev, replicate(local), handoff(local), failover(local))
}

func rawRequest(cmd *cobra.Command, local *app.Service) error {
	raw, err := io.ReadAll(io.LimitReader(cmd.InOrStdin(), mesh.MaxLine+1))
	if err != nil {
		return err
	}
	if len(raw) > mesh.MaxLine {
		return errors.New("mesh control request exceeds 64 KiB")
	}
	raw = bytes.TrimSpace(raw)
	if !bytes.HasPrefix(raw, []byte("{")) || !json.Valid(raw) {
		return errors.New("expected one JSON object on stdin")
	}
	return writeControlResponse(cmd, local, raw)
}

func writeControlResponse(cmd *cobra.Command, local *app.Service, raw json.RawMessage) error {
	client, _, err := startMesh(cmd.Context(), local, nil)
	if err != nil {
		return err
	}
	reply, err := client.Raw(cmd.Context(), raw)
	if err != nil {
		return err
	}
	_, err = cmd.OutOrStdout().Write(reply)
	return err
}

func membershipRequest(cmd *cobra.Command, args []string) (mesh.Request, error) {
	req := mesh.Request{Op: cmd.Name()}
	switch req.Op {
	case "join":
		if len(args) > 0 {
			req.Ticket = args[0]
		} else {
			line, err := bufio.NewReaderSize(cmd.InOrStdin(), mesh.MaxLine).ReadSlice('\n')
			if err != nil && !errors.Is(err, io.EOF) {
				return req, fmt.Errorf("reading ticket: %w", err)
			}
			req.Ticket = string(line)
		}
		req.Ticket = strings.TrimSpace(req.Ticket)
		if req.Ticket == "" || len(req.Ticket) >= mesh.MaxLine {
			return req, errors.New("expected a single invitation ticket under 64 KiB")
		}
	case "accept":
		req.Code = args[0]
	case "revoke":
		req.Name = args[0]
	}
	return req, nil
}

func runMembership(cmd *cobra.Command, local *app.Service, args []string, setup *mesh.Setup, asJSON bool) error {
	req, err := membershipRequest(cmd, args)
	if err != nil {
		return err
	}
	client, _, err := startMesh(cmd.Context(), local, setup)
	if err != nil {
		return err
	}
	reply, err := client.Call(cmd.Context(), req)
	if err != nil {
		return err
	}
	return printMembership(cmd, reply, asJSON)
}

func printMembership(cmd *cobra.Command, reply mesh.Reply, asJSON bool) error {
	var err error
	out := cmd.OutOrStdout()
	if asJSON {
		_, err = out.Write(reply.Raw)
		return err
	}
	switch cmd.Name() {
	case "machines":
		if reply.Self != nil {
			_, _ = fmt.Fprintln(out, reply.Self.Name, reply.Self.ID, "(this machine)")
		}
		for _, peer := range reply.Peers {
			state := "offline"
			if peer.Online {
				state = "online"
			}
			_, _ = fmt.Fprintln(out, peer.Name, peer.ID, state)
		}
		for _, p := range reply.Pending {
			_, _ = fmt.Fprintln(out, p.Name, p.ID, "pending", p.Code)
		}
	case "invite":
		_, err = fmt.Fprintln(out, reply.Ticket)
		expires := time.Unix(reply.ExpiresAt, 0).Local().Format(time.RFC3339)
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), "expires", expires)
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), "share only with a trusted machine. acceptance lets all members and their paired browsers read files and run commands across the mesh.")
	case "join":
		_, err = fmt.Fprintf(out, "compare code %s with albedo machines on %s (%s)\n"+
			"if it matches, run albedo accept %s there\n"+
			"this grants all mesh members and their paired browsers access to files and commands here.\n", reply.Code, reply.Name, reply.ID, reply.Code)
	case "accept":
		_, err = fmt.Fprintln(out, "accepted", reply.Name, reply.ID)
	case "revoke":
		_, err = fmt.Fprintln(out, "revoked", reply.Name, reply.ID)
	}
	return err
}

func startMesh(ctx context.Context, local *app.Service, setup *mesh.Setup) (mesh.Client, *daemon.Connection, error) {
	client := mesh.Client{Home: config.HomeDir()}
	if setup != nil {
		if err := client.Enable(*setup); err != nil {
			return client, nil, err
		}
	} else if err := client.RequireEnabled(); err != nil {
		return client, nil, err
	}
	conn, err := local.Connect(ctx)
	return client, conn, err
}

// Route retains the resolved identity for read-only fallback. A failed read
// must not resolve a name twice: the name could have changed hands.
type Route struct {
	Local *daemon.Connection
	Owner string
}

func (route *Route) Connect(ctx context.Context, local *app.Service, name string) (*daemon.Connection, error) {
	if name == "" {
		return nil, errors.New("--on requires a paired machine name or ID")
	}
	client, conn, err := startMesh(ctx, local, nil)
	if err != nil {
		return nil, err
	}
	reply, err := client.Call(ctx, mesh.Request{Op: "machines"})
	if err != nil {
		return nil, err
	}
	id, err := reply.Resolve(name)
	if err != nil {
		return nil, err
	}
	route.Local, route.Owner = conn, id
	return daemon.AttachPeer(ctx, mesh.Target{Client: client, ID: id})
}
