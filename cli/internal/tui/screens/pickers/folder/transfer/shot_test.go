// The /cd question box in each state shown by the shot gallery.
package transfer

import (
	"errors"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

const cdShotTarget = "vassago:/home/ana/fleet"

func init() {
	ready := daemon.TransferPreflight{Available: true, TargetDaemon: protocol.TransferTargetDaemon{Host: "vassago", Home: new("/home/ana/.albedo")}, Sessions: []string{"a", "b"}}
	refused := daemon.TransferPreflight{Reason: new("vassago runs transfer protocol 1, this daemon 2; update albedo on vassago"), TargetDaemon: protocol.TransferTargetDaemon{Host: "vassago"}}
	lacks := "core/sessions here lacks pending_switch_caller, pending_switch_provider, pending_switch_model"
	older := daemon.TransferPreflight{Reason: new(lacks), Code: new(daemon.TransferTargetOlder), TargetDaemon: protocol.TransferTargetDaemon{Host: "vassago", Home: new("/home/ana/.albedo")}, Sessions: []string{"a"}}
	pickOne := cdShotPicks(1)
	pickTwo := cdShotPicks(2)
	noProfile := daemon.TransferPreflight{
		Reason: new("vassago has no claude profile: sign in there first"), TargetDaemon: protocol.TransferTargetDaemon{Host: "vassago"}, Sessions: []string{"a"},
		RunsThere: []daemon.RunsThere{{SessionID: "a", Name: "fleet rollout", Profile: "claude", Model: "claude-opus-5-5", Reason: new("vassago has no claude profile: sign in there first")}},
	}
	tuishots.Register("cd",
		tuishots.State{Name: "checking", View: cdShot(func(q *Question) {})},
		tuishots.State{Name: "available", View: cdShot(func(q *Question) { q.checked(ready, nil) })},
		tuishots.State{Name: "available-no", View: cdShot(func(q *Question) {
			q.checked(ready, nil)
			q.key(tea.KeyPressMsg{Code: tea.KeyDown})
		})},
		tuishots.State{Name: "unavailable", View: cdShot(func(q *Question) { q.checked(refused, nil) })},
		tuishots.State{Name: "unavailable-older", View: cdShot(func(q *Question) { q.checked(older, nil) })},
		tuishots.State{Name: "unavailable-extension", View: cdShot(func(q *Question) {
			q.checked(daemon.TransferPreflight{Reason: new("extension discord is built in here but failed to load, so it can't receive discord_bots"), Code: new(daemon.TransferExtensionUnavailable), TargetDaemon: protocol.TransferTargetDaemon{Host: "vassago"}, Sessions: []string{"a"}}, nil)
		})},
		tuishots.State{Name: "pick-one", View: cdShot(func(q *Question) { q.checked(pickOne, nil) })},
		tuishots.State{Name: "pick-one-second", View: cdShot(func(q *Question) {
			q.checked(pickOne, nil)
			q.key(keyDown)
			q.key(keyDown)
			q.key(keyEnter)
		})},
		tuishots.State{Name: "pick-two", View: cdShot(func(q *Question) {
			q.checked(pickTwo, nil)
			q.key(keyUp)
			q.key(keyUp)
		})},
		tuishots.State{Name: "pick-none-available", View: cdShot(func(q *Question) { q.checked(noProfile, nil) })},
		tuishots.State{Name: "unreachable", View: cdShot(func(q *Question) {
			q.checked(daemon.TransferPreflight{}, errors.New("could not check vassago: ssh: connect to host vassago port 22: Operation timed out"))
		})},
		tuishots.State{Name: "moving", View: cdShot(func(q *Question) {
			q.checked(ready, nil)
			q.phase, q.move = cdMoving, cdShotCopying()
		})},
		tuishots.State{Name: "attaching", View: cdShot(func(q *Question) {
			q.checked(ready, nil)
			q.phase = cdAttaching
		})},
		tuishots.State{Name: "failed", View: cdShot(func(q *Question) {
			q.checked(ready, nil)
			q.phase, q.failure = cdFailed, "vassago refused the copy: 507 transfer_space, needs 1.1 GiB, has 400 MiB"
		})},
		tuishots.State{Name: "failed-older", View: cdShot(func(q *Question) {
			q.checked(ready, nil)
			q.phase, q.failure = cdFailed, lacks
			q.move = daemon.Move{State: "failed", Target: cdShotTarget, Error: &protocol.SafeReason{Code: daemon.TransferTargetOlder, Detail: lacks}}
		})},
		tuishots.State{Name: "failed-unsupported", View: cdShot(func(q *Question) {
			q.checked(ready, nil)
			missing := "this daemon has no extension discord to receive discord_bots"
			q.phase, q.failure = cdFailed, missing
			q.move = daemon.Move{State: "failed", Target: cdShotTarget, Error: &protocol.SafeReason{Code: daemon.TransferUnsupported, Detail: missing}}
		})},
		tuishots.State{Name: "hidden-progress", View: cdShot(func(q *Question) {
			q.checked(ready, nil)
			q.phase, q.hidden, q.move = cdMoving, true, cdShotCopying()
		})},
		tuishots.State{Name: "checklist", View: cdShot(func(q *Question) { checklistShot(q, cdShotBindings()) })},
		tuishots.State{Name: "checklist-later", View: cdShot(func(q *Question) {
			checklistShot(q, cdShotBindings())
			q.key(tea.KeyPressMsg{Code: tea.KeyDown})
		})},
		tuishots.State{Name: "checklist-empty", View: cdShot(func(q *Question) { checklistShot(q, nil) })},
		tuishots.State{Name: "checklist-notes", View: cdShot(func(q *Question) {
			checklistShot(q, cdShotBindings())
			q.move.Lost = cdShotNotes()
		})},
		tuishots.State{Name: "checklist-notes-only", View: cdShot(func(q *Question) {
			checklistShot(q, nil)
			q.move.Lost = cdShotNotes()
		})},
		tuishots.State{Name: "checklist-reading", View: cdShot(func(q *Question) {
			q.transferID, q.phase, q.listed = "t", cdMoving, true
		})},
		tuishots.State{Name: "finishing", View: cdShot(func(q *Question) {
			checklistShot(q, cdShotBindings())
			q.phase = cdFinishing
		})},
		tuishots.State{Name: "finish-partial", View: cdShot(func(q *Question) {
			bindings := cdShotBindings()
			for i, status := range []string{"disarmed", "disarmed", "failed", "pending"} {
				bindings[i].Status = status
			}
			bindings[2].Error = new("the webhook could not be disabled: database is locked")
			checklistShot(q, bindings)
			q.move.Error = &protocol.SafeReason{Detail: "1 of 4 could not be disarmed; the move waits in its checklist"}
		})},
	)
}

// cdShotCopying is a move part of the way through its copy.
func cdShotCopying() daemon.Move {
	move := daemon.Move{State: "copying"}
	move.Progress.BytesDone, move.Progress.BytesTotal = 20_100_000, 48_600_000
	return move
}

// cdShotPicks is an available move of n sessions, each of which vassago can
// run only on another profile than its own, beside one it runs as it is.
func cdShotPicks(n int) daemon.TransferPreflight {
	p := daemon.TransferPreflight{Available: true, TargetDaemon: protocol.TransferTargetDaemon{Host: "vassago", Home: new("/home/ana/.albedo")}, Sessions: []string{"a", "b", "c"}}
	p.RunsThere = []daemon.RunsThere{
		{SessionID: "a", Name: "fleet rollout", Profile: "claude", Model: "claude-opus-5-5", Reason: new("vassago has no claude profile"), Alternatives: []string{"bedrock", "vertex"}},
		{SessionID: "b", Name: "scout", Profile: "codex", Model: "gpt-5.6-luna", Ok: true},
		{SessionID: "c", Name: "reviewer", Profile: "openrouter", Model: "kimi-k3", Reason: new("vassago's openrouter profile does not list kimi-k3 and may refuse it"), Alternatives: []string{"opencode-zen"}},
	}
	if n == 1 {
		p.RunsThere = p.RunsThere[:2]
		p.Sessions = p.Sessions[:2]
	}
	return p
}

// cdShotBindings are one binding of every kind a checklist lists.
func cdShotBindings() []daemon.MoveBinding {
	return []daemon.MoveBinding{
		{Kind: "schedule", ID: "s1", Label: "morning fleet report", Detail: "every 24h · summarise last night's rollouts and post the failures", Status: "pending"},
		{Kind: "heartbeat", ID: "h1", Label: "deploy queue", Detail: "every 15m · check the deploy queue", Status: "pending"},
		{Kind: "webhook", ID: "w1", Label: "github pushes", Detail: "github pushes", OldURL: new("https://valefar.tail0a1b.ts.net:8790/hooks/wh_3f9a2c"), NewURL: new("https://vassago.tail0a1b.ts.net:8790/hooks/wh_3f9a2c"), Status: "pending"},
		{Kind: "discord", ID: "d1", Label: "albedo#4471", Detail: "#fleet, #deploys and DMs from ana", Status: "pending"},
	}
}

// cdShotNotes are what a target says when it goes live: two hooks of one
// name from a parent and its child, and a bot.
func cdShotNotes() []string {
	return []string{
		"webhook alerts (wh_3f9a2c): rotate its secret here; it refuses deliveries until then",
		"webhook alerts (wh_81d0e7): rotate its secret and turn it on here; it refuses deliveries until then",
		"Discord bot albedo#4471 (d_5c21): enter its token here to bring it online",
	}
}

func checklistShot(q *Question, bindings []daemon.MoveBinding) {
	q.transferID, q.phase, q.listed = "t", cdChecklist, true
	q.move = daemon.Move{State: "checklist", Target: cdShotTarget, Bindings: bindings}
}

func TestShotGallery(t *testing.T) { tuishots.RenderGallery(t) }

func cdShot(setup func(*Question)) func(width, height int) string {
	return func(width, height int) string {
		q := newCDQuestion("a", cdShotTarget, nil)
		setup(q)
		if !q.Visible() {
			return q.HiddenStatus()
		}
		// The terminal client reserves its outer rows and side gutters.
		innerWidth, innerHeight := width-4, height-2
		return widgets.Overlay("", q.View(innerWidth, innerHeight), innerWidth, innerHeight)
	}
}
