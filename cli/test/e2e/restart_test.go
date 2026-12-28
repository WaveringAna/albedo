//go:build unix

// Clients built before a real daemon restart follow their session to the
// restarted daemon: a ChatClient refreshes its connection for a read and the
// next turn without losing the first turn's transcript, and an open TUI
// session stream keeps going and shows that turn. A fake daemon cannot
// exercise process lifetime, rediscovery through daemon.json, or on-disk
// session persistence.
package e2e

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/tui"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// restartDaemon replaces the suite daemon under the same hermetic home and
// records its new pid for later scenarios.
func restartDaemon(t *testing.T) daemon.ConnectionSnapshot {
	t.Helper()
	old := suite.daemonPID

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := daemon.StopDaemon(ctx, conn(t), false); err != nil {
		t.Fatalf("shutdown request: %v", err)
	}
	if !awaitExit(old, 15*time.Second) {
		t.Fatalf("daemon %d did not exit after shutdown", old)
	}

	if _, stderr, err := runCLI("sessions"); err != nil {
		t.Fatalf("rebooting the daemon: %v\n%s", err, stderr)
	}
	snap, err := readDaemonSnapshot(suite.home)
	if err != nil {
		t.Fatal(err)
	}
	if snap.Pid == old {
		t.Fatalf("restart reused daemon %d", old)
	}
	suite.daemonPID = snap.Pid
	return snap
}

// openWorkspace boots a TUI workspace on session against the suite daemon.
// Timers fire at once, so a reconnect step does not wait out its delay.
func openWorkspace(t *testing.T, session *daemon.Session) *tui.Workspace {
	t.Helper()
	settings, err := daemon.GetSettings(t.Context(), conn(t))
	if err != nil {
		t.Fatal(err)
	}
	sessions, err := daemon.ListSessions(t.Context(), conn(t))
	if err != nil {
		t.Fatal(err)
	}
	app := tui.NewWorkspace(conn(t), tui.Bootstrap{Sessions: sessions, Settings: settings}, session, session.Workspace, false, nil)
	immediate := func(_ time.Duration, fn func(time.Time) tea.Msg) tea.Cmd {
		return func() tea.Msg { return fn(time.Unix(1_750_000_000, 0)) }
	}
	app.Tick = immediate
	app.Client.Update(tea.WindowSizeMsg{Width: 80, Height: 22})
	t.Cleanup(app.Chat.Close)
	return app
}

// streamMessages runs commands independently, like Bubble Tea: one pending
// stream read must not keep the status result or a terminal notice from
// reaching the model.
func streamMessages(ctx context.Context, cmd tea.Cmd, inbox chan<- tea.Msg) {
	if cmd == nil {
		return
	}
	go func() {
		msg := cmd()
		if batch, ok := msg.(tea.BatchMsg); ok {
			for _, next := range batch {
				streamMessages(ctx, next, inbox)
			}
			return
		}
		if msg != nil {
			select {
			case inbox <- msg:
			case <-ctx.Done():
			}
		}
	}()
}

// The daemon closes its sessions before it stops listening, so an open stream
// sees its session stop first. That is a restart, not a failed session.
func TestClientsFollowTheSessionAcrossADaemonRestart(t *testing.T) {
	profile := providerRoute(t, echoReply)
	id := newSession(t, t.TempDir())
	session, err := daemon.GetSession(t.Context(), conn(t), id)
	if err != nil {
		t.Fatal(err)
	}
	app := openWorkspace(t, &session)
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
	defer cancel()
	inbox := make(chan tea.Msg, 32)
	pump := func(until func(daemon.StreamEvent) bool) {
		t.Helper()
		for {
			select {
			case msg := <-inbox:
				if result, ok := msg.(tui.ChatStreamResultMsg); ok {
					t.Fatalf("the restart stopped the stream: %v", result.Err)
				}
				_, cmd := app.Client.Update(msg)
				streamMessages(ctx, cmd, inbox)
				if event, ok := msg.(tui.ChatStreamEventMsg); ok && until(event.Event) {
					return
				}
			case <-ctx.Done():
				t.Fatalf("stream did not reach expected state:\n%s", ansi.Strip(app.Client.View().Content))
			}
		}
	}
	streamMessages(ctx, app.Chat.Init(), inbox)
	pump(func(event daemon.StreamEvent) bool { return event.Type == daemon.EventReset })

	// Reads and turns use the same client across the restart so they exercise
	// connection recovery rather than a new attachment.
	shared := conn(t)
	client := daemon.NewChatClient(shared, id)
	prompt1 := "turn before the restart"
	if _, err = client.Send(context.Background(), prompt1, nil); err != nil {
		t.Fatalf("first send: %v", err)
	}
	waitIdle(t, id, profile, 1)

	oldSnap := shared.Snapshot()
	snap := restartDaemon(t)

	page, err := client.History(context.Background(), 0, 120)
	if err != nil || len(page.Events) == 0 {
		t.Fatalf("read recovery after restart: %+v, %v", page, err)
	}
	prompt2 := "turn after the restart"
	sent, err := client.Send(context.Background(), prompt2, nil)
	if err != nil || !sent.OK {
		t.Fatalf("second send through the same client after the restart: ok=%v err=%v", sent.OK, err)
	}
	pump(func(event daemon.StreamEvent) bool {
		return event.Type == daemon.EventMessage && strings.Contains(event.Text, "echo: "+prompt2)
	})
	waitIdle(t, id, profile, 2)

	// The shared connection must now describe the restarted daemon, not the
	// one it was built on.
	current := shared.Snapshot()
	if current.Pid != snap.Pid {
		t.Errorf("connection pid is %d, restarted daemon is %d", current.Pid, snap.Pid)
	}
	if current.Token != snap.Token {
		t.Errorf("connection token is not the restarted daemon's")
	}
	if want := fmt.Sprintf("http://127.0.0.1:%d", snap.Port); shared.BaseURL() != want {
		t.Errorf("connection base url is %s, want %s", shared.BaseURL(), want)
	}
	if current.Token == oldSnap.Token {
		t.Errorf("the token never changed, so this run did not exercise a real restart")
	}

	// Both turns crossed the whole stack to the provider, and the transcript
	// survived the restart in the same session.
	requests := suite.provider.requests(profile)
	if len(requests) < 2 {
		t.Fatalf("provider profile %s saw %d requests, want one per turn", profile, len(requests))
	}
	body, _ := requests[len(requests)-1]["body"].(map[string]any)
	if forwarded := lastUserText(body); !strings.Contains(forwarded, prompt2) {
		t.Errorf("last provider request does not carry the post-restart prompt: %q", forwarded)
	}
	reply := strings.Join(messageText(durableHistorySnapshot(t, id)), "\n")
	if !strings.Contains(reply, "echo: "+prompt1) || !strings.Contains(reply, "echo: "+prompt2) {
		t.Fatalf("transcript after the restart is missing a turn; got:\n%s", reply)
	}
}
