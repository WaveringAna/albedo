// Package terminal owns interactive confirmation, notices, and Bubble Tea launch.
package terminal

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime/debug"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/tui/screens/settings/fields"

	"albedo/cli/internal/app"
	"albedo/cli/internal/attach"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/tui"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/mattn/go-isatty"
)

type Service struct {
	In          io.Reader
	Out, Err    io.Writer
	OpenBrowser func(string)
	Home        string
	Capable     bool
}

func IsTTY(in io.Reader, out io.Writer) bool {
	input, inputOK := in.(*os.File)
	output, outputOK := out.(*os.File)
	return inputOK && outputOK && isatty.IsTerminal(input.Fd()) && isatty.IsTerminal(output.Fd())
}

// announceMigration presents retained daemon notices before the full screen opens.
func (t *Service) announceMigration(ctx context.Context, conn *daemon.Connection, settings daemon.Settings) (daemon.Settings, error) {
	server, err := daemon.ProbeServer(ctx, conn)
	if err != nil {
		return daemon.Settings{}, err
	}
	dismissed := slices.Clone(settings.UI.DismissedNotices)
	shown := false
	for _, notice := range server.Notices {
		if slices.Contains(dismissed, notice.ID) {
			continue
		}
		if _, err = fmt.Fprintln(t.Out, notice.Message); err != nil {
			return daemon.Settings{}, err
		}
		dismissed = append(dismissed, notice.ID)
		shown = true
	}
	if !shown {
		return settings, nil
	}
	if _, err = fmt.Fprint(t.Out, "Press Enter to continue. "); err != nil {
		return daemon.Settings{}, err
	}
	_, err = bufio.NewReader(t.In).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return daemon.Settings{}, err
	}
	if _, err = daemon.PatchUI(ctx, conn, settings.UI.ETag, protocol.UISettingsPatch{DismissedNotices: protocol.SetPatch(dismissed)}); err != nil {
		return daemon.Settings{}, err
	}
	// Acknowledgement changes the UI validator; seed the TUI from that result.
	return daemon.GetSettings(ctx, conn)
}

// Confirmed reads a [y/N] answer. A late reply to the terminal's startup
// queries can precede it.
func Confirmed(answer string) bool {
	switch strings.ToLower(strings.TrimSpace(ansi.Strip(answer))) {
	case "y", "yes":
		return true
	}
	return false
}

func (t *Service) Open(ctx context.Context, prepared app.PreparedOpen) error {
	final, err := t.runApp(ctx, prepared, func(settings daemon.Settings) *tui.Workspace {
		var listErr error
		sessions := prepared.Sessions
		if prepared.Selected == nil {
			sessions, listErr = tui.SessionsUnderSavedFilter(ctx, prepared.Connection, prepared.Sessions)
		}
		bootstrap := tui.Bootstrap{Sessions: sessions, Settings: settings}
		machines := attach.PairedMachines()
		if id := prepared.Connection.MachineID(); id != "" {
			bootstrap.MachineName = machines.Name(ctx, id)
		} else {
			bootstrap.Machines = machines
		}
		//nolint:contextcheck // NewWorkspace registers interactive Bubble Tea fetch callbacks that run on the event loop
		workspace := tui.NewWorkspace(prepared.Connection, bootstrap, prepared.Selected, prepared.Workspace, prepared.LoginRequired, t.OpenBrowser)
		if listErr != nil {
			workspace.AddError("Could not apply the saved filter. Showing all sessions. " + listErr.Error())
		}
		return workspace
	})
	if err != nil {
		return err
	}
	if final.ActiveSession != nil {
		command := "albedo resume"
		if id := prepared.Connection.MachineID(); id != "" {
			command += " --on " + id
		}
		_, err = fmt.Fprintf(t.Out, "To reopen this session, run %s %s\n", command, final.ActiveSession.ID)
	}
	return err
}

func (t *Service) Login(ctx context.Context, prepared app.PreparedOpen, workspace, name string) error {
	//nolint:contextcheck // NewLoginWorkspace registers interactive Bubble Tea fetch callbacks that run on the event loop
	_, err := t.runApp(ctx, prepared, func(settings daemon.Settings) *tui.Workspace {
		return tui.NewLoginWorkspace(prepared.Connection, tui.Bootstrap{Settings: settings}, workspace, name, t.OpenBrowser)
	})
	return err
}

func (t *Service) runApp(ctx context.Context, prepared app.PreparedOpen, build func(daemon.Settings) *tui.Workspace) (*tui.Workspace, error) {
	settings, err := t.announceMigration(ctx, prepared.Connection, prepared.Settings)
	if err != nil {
		return nil, err
	}
	if err = chrome.DetectInk(); err != nil {
		return nil, err
	}
	fields.LoadPrefs()
	leanHeap()
	model := build(settings)
	var root tea.Model = model.Client
	if pane := herdrPane(ctx, model); pane != nil {
		root = pane
		defer pane.close()
	}
	options := []tea.ProgramOption{tea.WithInput(t.In), tea.WithOutput(t.Out)}
	resume := newResumeModel(root, model, t)
	if resume != nil {
		root = resume
		options = append(options, tea.WithFilter(resume.filter))
	}
	program := tea.NewProgram(root, options...)
	if resume != nil {
		stopWatching := watchContinue(program)
		defer stopWatching()
	}
	stopCancellation := context.AfterFunc(ctx, func() { program.Send(tea.Quit()) })
	defer stopCancellation()
	_, err = program.Run()
	if resume != nil && resume.last != "" && model.UserQuit && err == nil && ctx.Err() == nil {
		_, _ = io.WriteString(t.Out, resumeRecord(resume.token, "", os.Getpid(), time.Now().Unix()))
	}
	//nolint:contextcheck // Close cancels in-flight daemon sign-ins even after ctx is already canceled
	if cleanup := model.Close(); cleanup != nil {
		cleanup()
	}
	if ctx.Err() != nil {
		return model, ctx.Err()
	}
	return model, err
}

func (t *Service) ConfirmCleanup(sessions bool) (bool, error) {
	if !t.Capable {
		return false, errors.New("no files have been removed; run cleanup in a terminal to confirm, or add --yes to approve the changes shown above")
	}
	prompt := "Apply the cleanup shown above? [y/N] "
	if sessions {
		prompt = "Permanently delete the sessions listed above? [y/N] "
	}
	if _, err := fmt.Fprint(t.Out, prompt); err != nil {
		return false, err
	}
	answer, err := bufio.NewReader(t.In).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return false, err
	}
	return Confirmed(answer), nil
}

// leanHeap lets the heap grow half past what it holds before collecting,
// not the default doubling: a terminal UI idles at a few kilobytes a second,
// so the extra collections cost nothing a person would see and the resident
// size drops by a sixth. A GOGC set in the environment still wins.
func leanHeap() {
	if os.Getenv("GOGC") == "" {
		debug.SetGCPercent(50)
	}
}
