package tui

import (
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/testutil/tuishots"
	"albedo/cli/internal/tui/chat/transcript"
	"albedo/cli/internal/tui/screens/pickers/personas"
	"albedo/cli/internal/tui/screens/settings/fields"
)

func init() {
	tuishots.Register("personas",
		tuishots.State{Name: "persona-chat-name", View: func(width, height int) string {
			conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
			session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
			m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
			m.AgentName = "Clementine"
			m.Status.Idle = true
			m.SetSize(width, height)
			m.appendSettledEntry(transcript.Entry{Kind: transcript.EntryUser, Speaker: "You", Text: "Will you keep these instructions when we resume?", Timestamp: 8})
			m.appendSettledEntry(transcript.Entry{Kind: transcript.EntryAssistant, Speaker: m.AgentName, Text: "The persona stays pinned when this session resumes.", Timestamp: 9})
			m.refreshViewportContent()
			return m.View()
		}},
		tuishots.State{Name: "new-session-persona-error", View: func(width, height int) string {
			conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
			m := NewWorkspace(conn, Bootstrap{}, nil, "/work/project", false, nil)
			m.Client.Dispatch(tea.WindowSizeMsg{Width: width, Height: height})
			m.Client.Dispatch(widgets.PickerSelectMsg{ID: "new"})
			m.Client.Dispatch(personas.LoadFailedMsg{Gen: m.PersonaPicker.Generation(), Err: errors.New("catalog unavailable")})
			return m.Client.View().Content
		}},
	)
}

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }

func init() {
	tuishots.Register("chat",
		tuishots.State{Name: "generating-titled", View: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID:  "p1",
				Name:    "python",
				Phase:   "generating",
				Title:   new("find which go files label python cells"),
				Preview: &daemon.ToolCodePreview{Text: "# find which go files label python cells\nprint(1)"},
			}, w, h)
		}},
		tuishots.State{Name: "generating-untitled", View: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID:  "p2",
				Name:    "python",
				Phase:   "generating",
				Preview: &daemon.ToolCodePreview{Text: "import os\nprint(os.getcwd())"},
			}, w, h)
		}},
		tuishots.State{Name: "running-titled", View: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID:  "p3",
				Name:    "python",
				Phase:   "running",
				Title:   new("find which go files label python cells"),
				Preview: &daemon.ToolCodePreview{Text: "print(1)"},
			}, w, h)
		}},
		tuishots.State{Name: "running-cjk", View: func(w, h int) string {
			return renderLiveChatShot(&daemon.ToolProgress{
				CallID: "p4",
				Name:   "python",
				Phase:  "running",
				Title:  new("東京e\u0301界のファイルを検索する"),
			}, w, h)
		}},
		tuishots.State{Name: "settled-titled", View: func(w, h int) string {
			return renderSettledChatShot("find which go files label python cells", "# find which go files label python cells\nprint(1)", w, h)
		}},
		tuishots.State{Name: "settled-no-title", View: func(w, h int) string {
			return renderSettledChatShot("", "import os\nprint(os.getcwd())", w, h)
		}},
		tuishots.State{Name: "settled-long-title", View: func(w, h int) string {
			return renderSettledChatShot("examine and categorize all repository files across multiple nested directory structures to compute statistics", "# examine and categorize all repository files across multiple nested directory structures to compute statistics\nx = 1", w, h)
		}},
		tuishots.State{Name: "settled-cjk-title", View: func(w, h int) string {
			return renderSettledChatShot("東京e\u0301界のファイルを検索する", "# 東京e\u0301界のファイルを検索する\nprint('done')", w, h)
		}},
		tuishots.State{Name: "compaction-preparing", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "preparing"}, w, h)
		}},
		tuishots.State{Name: "compaction-pre-hook", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "pre_compact_hook", Hook: new("keep-tasks")}, w, h)
		}},
		tuishots.State{Name: "compaction-pre-hook-asking", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "pre_compact_hook", Hook: new("keep-tasks"), Asking: new(true)}, w, h)
		}},
		tuishots.State{Name: "compaction-post-hook", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "post_compact_hook", Hook: new("hooks.json")}, w, h)
		}},
		tuishots.State{Name: "compaction-summarizing-start", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "summarizing", Total: new(int64(5))}, w, h)
		}},
		tuishots.State{Name: "compaction-summarizing-partial", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "summarizing", Completed: 2, Total: new(int64(5))}, w, h)
		}},
		tuishots.State{Name: "compaction-merging-partial", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "merging", Completed: 1, Total: new(int64(3))}, w, h)
		}},
		tuishots.State{Name: "compaction-notes-partial", View: func(w, h int) string {
			return renderCompactionChatShot(&protocol.CompactionProgress{Strategy: "coding-lcm", Stage: "notes", Completed: 1, Total: new(int64(2))}, w, h)
		}},
		tuishots.State{Name: "compaction-legacy", View: func(w, h int) string { return renderCompactionChatShot(nil, w, h) }},
		tuishots.State{Name: "usage-cost", View: func(w, h int) string {
			return renderUsageChatShot(daemon.Usage{
				Model:              new("claude-haiku-5.5"),
				PromptTokens:       new(int64(396_000)),
				CachedPromptTokens: new(int64(392_000)),
				CompletionTokens:   new(int64(1_100)),
				Spent:              &daemon.Cost{Usd: 0.4213, Basis: daemon.BasisCounted},
			}, w, h)
		}},
		tuishots.State{Name: "usage-cost-below-a-cent", View: func(w, h int) string {
			return renderUsageChatShot(daemon.Usage{
				Model:              new("claude-haiku-5.5"),
				PromptTokens:       new(int64(1_200)),
				CachedPromptTokens: new(int64(0)),
				Spent:              &daemon.Cost{Usd: 0.0018, Basis: daemon.BasisCharged},
			}, w, h)
		}},
		tuishots.State{Name: "usage-no-charge", View: func(w, h int) string {
			return renderUsageChatShot(daemon.Usage{
				Model:              new("deepseek-v4.1-flash"),
				PromptTokens:       new(int64(32_000)),
				CachedPromptTokens: new(int64(24_000)),
			}, w, h)
		}},
		tuishots.State{Name: "usage-size-after-compaction", View: func(w, h int) string {
			// A compaction made no call: the footer shows the strategy's size.
			return renderUsageChatShot(daemon.Usage{
				Model:        new("claude-haiku-5.5"),
				PromptTokens: new(int64(12_400)),
				TotalTokens:  new(int64(12_400)),
				Size: &daemon.Size{
					Tokens:    12_400,
					Measured:  &daemon.MeasuredSize{Tokens: 9_200, Source: daemon.SizeCounted},
					Estimated: &daemon.EstimatedSize{Tokens: 3_200, Correction: &daemon.SizeCorrection{PerMille: 1_310, State: daemon.SizeCalibrated}},
				},
				Spent: &daemon.Cost{Usd: 0.4213, Basis: daemon.BasisCounted},
			}, w, h)
		}},
		tuishots.State{Name: "usage-size-counted", View: func(w, h int) string {
			return renderUsageChatShot(daemon.Usage{
				Model:        new("claude-haiku-5.5"),
				PromptTokens: new(int64(12_400)),
				TotalTokens:  new(int64(12_400)),
				Size:         &daemon.Size{Tokens: 12_400, Measured: &daemon.MeasuredSize{Tokens: 12_400, Source: daemon.SizeReported}},
			}, w, h)
		}},
		tuishots.State{Name: "usage-cost-after-model-switch", View: func(w, h int) string {
			// The last call used the old model. The spend belongs to the session,
			// so it still shows.
			return renderUsageChatShotForModel(daemon.Usage{
				Model:              new("claude-haiku-5.5"),
				PromptTokens:       new(int64(396_000)),
				CachedPromptTokens: new(int64(392_000)),
				Spent:              &daemon.Cost{Usd: 0.4213, Basis: daemon.BasisCounted},
			}, "deepseek-v4.1-flash", w, h)
		}},
		tuishots.State{Name: "fast-off", View: func(w, h int) string { return renderFastChatShot(false, w, h) }},
		tuishots.State{Name: "fast-on", View: func(w, h int) string { return renderFastChatShot(true, w, h) }},
		tuishots.State{Name: "direnv-blocked", View: renderDirenvChatShot},
		tuishots.State{Name: "background-jobs-nested", View: renderBackgroundJobsChatShot},
		tuishots.State{Name: "cell-running-jobs", View: renderCellRunningJobsChatShot},
		tuishots.State{Name: "inline-skill", View: func(w, h int) string {
			return renderCommandMenuChatShot("Review this patch with $baby", w, h)
		}},
		tuishots.State{Name: "command-argument-choices", View: func(w, h int) string {
			return renderCommandMenuChatShot("/reload ", w, h)
		}},
		tuishots.State{Name: "command-argument-filtered", View: func(w, h int) string {
			return renderCommandMenuChatShot("/reload m", w, h)
		}},
		tuishots.State{Name: "command-live-output", View: func(w, h int) string {
			return renderCommandMenuChatShot("/live-output ", w, h)
		}},
		tuishots.State{Name: "live-output-session", View: func(w, h int) string {
			return renderNoticeChatShot("live output: off (this session)", w, h)
		}},
		tuishots.State{Name: "live-output-default", View: func(w, h int) string {
			return renderNoticeChatShot("live output: capped (default)", w, h)
		}},
		tuishots.State{Name: "shell-running", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-1", Command: "printf output", Status: "running", Output: "first\nsecond\nthird\nfourth\nfifth\nsixth\n", OutputBytes: 38}, false, w, h)
		}},
		tuishots.State{Name: "shell-collapsed", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-2", Command: "echo foobar", Status: "completed", ExitCode: new(int64(0)), Output: "foobar\nsecond\nthird\nfourth\nfifth\nsixth\n", OutputBytes: 39}, false, w, h)
		}},
		tuishots.State{Name: "shell-queued-for-agent", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-queued", Command: "echo foobar", Status: "completed", Delivery: "pending", Output: "foobar\n"}, false, w, h)
		}},
		tuishots.State{Name: "shell-sent-to-agent", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-sent", Command: "echo foobar", Status: "completed", Delivery: "delivered", Output: "foobar\n"}, false, w, h)
		}},
		tuishots.State{Name: "shell-legacy-unknown", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-legacy", Command: "echo foobar", Status: "completed", Delivery: "unknown", Output: "foobar\n"}, false, w, h)
		}},
		tuishots.State{Name: "shell-running-pending", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-running-pending", Command: "echo foobar", Status: "running", Delivery: "pending", Output: ""}, false, w, h)
		}},
		tuishots.State{Name: "shell-expanded", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-3", Command: "cat report.txt", Status: "completed", ExitCode: new(int64(0)), Output: "row 1\nrow 2\nrow 3\nrow 4\nrow 5\nrow 6\nrow 7\nrow 8\n", OutputBytes: 48}, true, w, h)
		}},
		tuishots.State{Name: "shell-empty", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-4", Command: "true", Status: "completed", ExitCode: new(int64(0))}, false, w, h)
		}},
		tuishots.State{Name: "shell-error", View: func(w, h int) string {
			msg := "permission denied"
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-5", Command: "./deploy.sh", Status: "failed", Error: &msg, Output: "could not execute command\n", OutputBytes: 23}, false, w, h)
		}},
		tuishots.State{Name: "shell-cancelled", View: func(w, h int) string {
			return renderShellChatShot(daemon.ShellCommand{ID: "shell-6", Command: "sleep 60", Status: "cancelled", Output: "stopped after 3 seconds\n", OutputBytes: 24}, false, w, h)
		}},
	)
	for index, sample := range transcript.Mood(transcript.MoodPreparing).FastAnimationSamples() {
		for tick := range sample.Frames {
			tuishots.Register("chat", tuishots.State{
				Name: fmt.Sprintf("fast-faces-%d-frame-%d", index, tick),
				View: func(w, h int) string { return renderFastFaceShot(sample.Seed, tick, w, h) },
			})
		}
	}
}

func renderLiveChatShot(progress *daemon.ToolProgress, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	client := daemon.NewChatClient(conn, session.ID)
	m := NewChatModel(session, client)
	m.handleStreamEvent(daemon.StreamEvent{
		Type:     daemon.EventToolProgress,
		Progress: progress,
	})
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

func renderSettledChatShot(title, code string, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	client := daemon.NewChatClient(conn, session.ID)
	m := NewChatModel(session, client)
	m.handleStreamEvent(daemon.StreamEvent{
		Type:       daemon.EventTool,
		ToolName:   "python",
		ToolTitle:  title,
		ToolArgs:   map[string]any{"code": code},
		ToolResult: `{"status":"ok","output":"done"}`,
	})
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

// Freeze only the displayed durations. Syntax highlighting can start its own
// timeout goroutine, which must run outside a synctest bubble.
func chatShotTime() time.Time { return time.Date(2026, 10, 14, 12, 0, 0, 0, time.UTC) }

func renderCompactionChatShot(progress *protocol.CompactionProgress, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.statusNow = chatShotTime
	phase := daemon.PhaseCompacting
	m.Status.Running, m.Status.Phase = true, &phase
	if progress != nil {
		progress.StartedAt = m.statusTime().Add(-67 * time.Second).Format(time.RFC3339)
	}
	m.Status.Compaction = progress
	m.SetSize(width, height)
	return m.View()
}

func renderFastFaceShot(seed int64, tick, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5", Fast: true}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Status.Running = true
	phase := daemon.PhasePreparing
	m.Status.Phase = &phase
	m.SetSize(width, height)
	m.ProgressFrame = tick
	m.moodSeed = seed
	return m.View()
}

// renderUsageChatShot renders a settled chat. Its footer shows the cache share
// of the last call and the total spend of the session.
func renderUsageChatShot(usage daemon.Usage, width, height int) string {
	return renderUsageChatShotForModel(usage, *usage.Model, width, height)
}

// renderUsageChatShotForModel renders the same footer as renderUsageChatShot,
// for a session whose current model is not the model of the usage.
func renderUsageChatShotForModel(usage daemon.Usage, model string, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: model, Provider: "github-copilot"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.statusNow = chatShotTime
	m.Usage = &usage
	window := 400_000
	m.window, m.windowModel = &window, usage.Model
	m.SetSize(width, height)
	return m.View()
}

func renderBackgroundJobsChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.statusNow = chatShotTime
	started := m.statusTime().Add(-2 * time.Minute).UnixMilli()
	cellID := "s/call-1"
	count := int64(2)
	m.Status.Idle = true
	m.Status.KernelJobs = &count
	m.Status.RunningJobs = []protocol.KernelJob{
		{ID: cellID, Command: "watch CI pipelines for 22b97eb1 and 03d1d869", Kind: "cell", StartedAt: started},
		{ID: "job-2", Command: "cargo test --release --locked", Kind: "command", ParentID: &cellID, StartedAt: started + 10_000},
		{ID: "job-3", Command: "nix develop -c npm --prefix web run check", Kind: "command", StartedAt: started - 30_000},
	}
	m.SetSize(width, height)
	return m.View()
}

func renderCellRunningJobsChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.statusNow = chatShotTime
	started := m.statusTime().Add(-time.Minute).UnixMilli()
	m.Status.Running = true
	m.rememberProgress(&daemon.ToolProgress{CallID: "call-1", Name: "python", Phase: "running"})
	m.Status.RunningJobs = []protocol.KernelJob{
		{ID: "f3a9", Command: "go -C cli test ./...", Kind: "command", StartedAt: started + 2000},
		{ID: "0b17", Command: "cargo test --release --locked", Kind: "command", StartedAt: started},
		{ID: "7c42", Command: "npm --prefix web run check", Kind: "command", StartedAt: started + 1000},
	}
	m.SetSize(width, height)
	return m.View()
}

func renderFastChatShot(fast bool, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5", Effort: "high", Fast: fast}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.SetSize(width, height)
	return m.View()
}

func renderShellChatShot(command daemon.ShellCommand, expanded bool, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	entry := transcript.NewShellEntry(command)
	if expanded {
		entry.CacheShellOutput(command.Output)
	}
	m.History.Append(entry)
	if expanded {
		m.Renderer = m.Renderer.Toggle(transcript.EntryKey(entry))
	}
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

func renderCommandMenuChatShot(input string, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	catalog := []daemon.SessionCommand{{
		Name:      "/reload",
		Arguments: []daemon.CommandArgument{{Name: "target", Description: "reload target", Choices: []string{"session", "models", "both"}}},
	}}
	catalog = append(catalog, daemon.SessionCommand{Name: "/babysit-pr", SkillName: "babysit-pr", Description: "Monitor a pull request through review and CI until the outstanding checks and comments are resolved."})
	liveOutput := "Show or choose how this session's replies stream to watchers (user only)."
	catalog = append(catalog,
		daemon.SessionCommand{Name: "/live-output", Description: liveOutput},
		daemon.SessionCommand{Name: "/live-output", Description: liveOutput, Arguments: []daemon.CommandArgument{{Name: "live_output", Description: "How this session's replies stream.", Choices: []string{"stream", "capped", "off", "default"}}}},
	)
	m.CommandMenu.SetCatalog(catalog)
	m.CommandMenu.SetChoiceNotes("/live-output", liveOutputNotes("capped"))
	m.TextArea.SetValue(input)
	m.SetSize(width, height)
	return m.View()
}

// renderNoticeChatShot is a fresh chat showing what a command answered.
func renderNoticeChatShot(notice string, width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.SetSize(width, height)
	m.AddNotice(notice)
	return m.View()
}

// renderDirenvChatShot is a fresh chat whose folder's .envrc direnv blocks.
func renderDirenvChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.SetSize(width, height)
	m.syncLocalPrompt(func(name string) bool { return name == "direnv" })
	blocked := m.localPrompt.Request()
	blocked.Envrc = session.Workspace + "/.envrc"
	m, _ = m.Update(blocked)
	m.refreshViewportContent()
	return m.View()
}

func init() {
	tuishots.Register("model",
		tuishots.State{Name: "effort-selector-default", View: effortSelectorShot("inherit", "medium", "")},
		tuishots.State{Name: "effort-selector-profile", View: effortSelectorShot("inherit", "medium", "high")},
		tuishots.State{Name: "effort-selector-model", View: effortSelectorShot("default", "", "high")},
		tuishots.State{Name: "effort-selector-bypass", View: effortSelectorShot("default", "medium", "high")},
		tuishots.State{Name: "effort-selector-override", View: effortSelectorShot("high", "medium", "")},
		tuishots.State{Name: "tier-selector-default", View: tierSelectorShot("")},
		tuishots.State{Name: "tier-selector-ultrafast", View: tierSelectorShot("ultrafast")},
		tuishots.State{Name: "blue-chat-saved", View: blueChatShot("daybreak_blue")},
		tuishots.State{Name: "blue-chat-standard", View: blueChatShot("")},
		tuishots.State{Name: "pretty-effort-selector", View: withNames(fields.NamesPretty, effortSelectorShot("inherit", "medium", "high"))},
		tuishots.State{Name: "chat-name", View: namedChatShot},
		tuishots.State{Name: "pretty-chat", View: withNames(fields.NamesPretty, namedChatShot)},
		tuishots.State{Name: "lowercase-chat", View: withNames(fields.NamesLowercase, namedChatShot)},
	)
}

func blueChatShot(access string) func(int, int) string {
	return func(width, height int) string {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
		session := &daemon.Session{ID: "shot-session", Workspace: "/work/albedo", Provider: "codex", Model: "gpt-5-codex", Effort: "high", CyberAccess: access}
		m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
		defer m.Close()
		m.SetSize(width, height)
		return m.View()
	}
}

func namedChatShot(width, height int) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "shot-session", Workspace: "/work/albedo", Provider: "codex", Model: "gpt-5-codex", Effort: "xhigh"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	defer m.Close()
	m.SetSize(width, height)
	m, _ = m.Update(chatModelNameMsg{SessionID: m.SessionID, Generation: m.Generation, Profile: m.Provider, Model: m.Model, Label: "GPT-5 Codex"})
	return m.View()
}

func withNames(names fields.NameStyle, draw func(int, int) string) func(int, int) string {
	return func(width, height int) string {
		before := fields.CurrentPreferences()
		defer func() { fields.SetPreferences(before) }()
		p := fields.CurrentPreferences()
		p.Names = names
		fields.SetPreferences(p)
		return draw(width, height)
	}
}

func effortSelectorShot(choice, modelDefault, profile string) func(int, int) string {
	return func(width, height int) string {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
		session := &daemon.Session{ID: "shot-session", Workspace: "/work/albedo", Provider: "codex", Model: "gpt-5-codex", Effort: choice}
		m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
		defer m.Close()
		m.SetSize(width, height)
		m.effortDefault, m.effortProfile = modelDefault, profile
		m.openEffortSelector([]string{"low", "medium", "high", "xhigh"})
		return m.View()
	}
}

func tierSelectorShot(sessionTier string) func(int, int) string {
	return func(width, height int) string {
		conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
		session := &daemon.Session{ID: "shot-session", Workspace: "/work/albedo", Provider: "nexus", Model: "accounts/fireworks/models/deepseek-v4p1-flash-1214", Tier: sessionTier}
		m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
		defer m.Close()
		m.SetSize(width, height)
		m.openCommandTier(&daemon.TierResult{
			Session: sessionTier, Default: "standard", Source: "the endpoint's /models list", Status: "supported",
			Available: []daemon.TierOption{
				{ID: "standard", Label: "standard"},
				{ID: "fast", Label: "fast"},
				{ID: "flex-spot", Label: "flex spot"},
				{ID: "spot", Label: "spot"},
				{ID: "ultrafast", Label: "ultrafast"},
				{ID: "us-spot", Label: "us spot"},
			},
		})
		return m.View()
	}
}

// Card selection must copy source, not ANSI escapes or wrapped panel padding.
// Daemon E2E cannot see the terminal's colored rows.

func init() {
	for _, light := range []bool{false, true} {
		theme := "dark"
		if light {
			theme = "light"
		}
		for _, sample := range []string{"python", "run", "wrapped", "file", "failed"} {
			tuishots.Register("cards", tuishots.State{Name: theme + "-" + sample, View: func(w, h int) string {
				before, styles := chrome.CurrentInk, chrome.DefaultStyles
				defer func() { chrome.CurrentInk, chrome.DefaultStyles = before, styles }()
				if light {
					palette := map[int]chrome.RGB{}
					for slot, hex := range map[int]string{chrome.AnsiRed: "#d20f39", chrome.AnsiGreen: "#40a02b", chrome.AnsiBlue: "#1e66f5", chrome.AnsiMagenta: "#8839ef", chrome.AnsiCyan: "#179299"} {
						palette[slot] = *chrome.ParseHex(hex)
					}
					colors, _ := chrome.MixInk(chrome.TermColors{Fg: chrome.ParseHex("#4c4f69"), Bg: chrome.ParseHex("#eff1f5"), Palette: palette})
					chrome.UseInk(colors)
				}
				conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
				session := &daemon.Session{ID: "s", Workspace: "/work", Model: "claude-opus-5-5"}
				m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
				m.Flags.Tools = true
				m.Status.Idle = true
				m.SetSize(w, h)
				m.appendSettledEntry(cardShotEntry(sample))
				m.refreshViewportContent()
				return m.View()
			}})
		}
	}
}

func cardShotEntry(sample string) transcript.Entry {
	code := "# count source files\nfrom pathlib import Path\npaths = list(Path('src').rglob('*.gleam'))\nprint(len(paths))"
	trace := &daemon.ToolTrace{}
	output := "42 source files"
	switch sample {
	case "run":
		code = "# check the tui package\njob = run('go', '-C', 'cli', 'test', './internal/tui')\nprint(await job.text())"
		trace.Activities = []daemon.ToolActivity{{Kind: "run", Target: "go -C cli test ./internal/tui -run 'TestShotGallery/cards' -count=1"}}
		output = "ok  albedo/cli/internal/tui  0.046s"
	case "wrapped":
		code = "message = \"" + strings.Repeat("東京 é source files and tests; ", 6) + "\"\nprint(message)"
		output = "done"
	case "failed":
		code = "# read the missing file\nopen('missing.txt').read()"
		output = "FileNotFoundError: missing.txt"
	case "file":
		code = "# display the source file\ndisplay(source, title='main.go')"
		trace.Activities = []daemon.ToolActivity{{Kind: "display", Target: "main.go", Detail: new("**main.go**\n\npackage main\n\nfunc main() {\n    println(\"hello\")\n}")}}
		output = ""
	}
	status := "completed"
	if sample == "failed" {
		status = "failed"
	}
	return transcript.Entry{Kind: transcript.EntryTool, ToolName: "python", ToolArgs: map[string]any{"code": code}, ToolResult: output, ToolStatus: status, ToolTrace: trace, Timestamp: 1}
}

func TestHighlightedCardCopiesPlainCode(t *testing.T) {
	tuishots.UseTerminal(t)
	entry := cardShotEntry("wrapped")
	renderer := transcript.NewRenderer("")
	for _, width := range []int{70, 120} {
		rows := renderer.ToolCard(entry, transcript.DisplayFlags{Tools: true}, width)
		// Select just the code; the output starts after the blank panel row.
		end := 1
		for end < len(rows) && transcript.RowText(rows[end]) != "" {
			end++
		}
		got := transcript.SelectedText(rows[1:end], transcript.Selection{Anchor: transcript.Point{Col: 1}, Head: transcript.Point{Row: end - 2, Col: width - 1}, Gutter: 1})
		if want := entry.ToolArgs["code"].(string); got != want {
			t.Fatalf("width %d: copied %q, want %q", width, got, want)
		}
	}
}

func init() {
	tuishots.Register("chat",
		tuishots.State{Name: "queued-editing", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				shotRunning(m)
				m.pendingUsers = []PendingUserTurn{
					{OperationID: "op-1", Text: "and check the narrow layout", At: 7, Queued: true},
					{OperationID: "op-2", Text: "then commit it, not the stash", At: 8, Queued: true, Images: []daemon.ImageAttachment{{MimeType: "image/png", Width: 1, Height: 1}}},
				}
				m.editing = &queuedEdit{id: "op-2", stash: editDraft{text: "a draft I was writing"}}
				m.TextArea.SetValue("then commit it [Image #1]")
				m.editing.loaded = m.TextArea.Value()
			})
		}},
		tuishots.State{Name: "started-sessions", View: func(w, h int) string {
			return renderChatShot(w, h, shotStarted)
		}},
		tuishots.State{Name: "started-sessions-selected", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				shotStarted(m)
				m.selectStarted(true)
				m.selectStarted(true)
			})
		}},
		tuishots.State{Name: "queued-already-read", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				shotRunning(m)
				m.pendingUsers = []PendingUserTurn{{OperationID: "op-1", Text: "and check the narrow layout", At: 7, Queued: true}}
				m.TextArea.SetValue("and check it on phone too")
				m.AddNotice("The agent already read that message, so it goes as it was sent.")
			})
		}},
	)
}

// shotStarted is a turn that started four sessions, each getting on differently.
func shotStarted(m *ChatModel) {
	m.appendSettledEntry(transcript.Entry{Kind: transcript.EntryUser, ID: "started-ask", Text: "do all four of these at once", Timestamp: 1_000})
	session := func(at int64, title, model, doing string, status daemon.AgentStatus) daemon.StartedSession {
		return daemon.StartedSession{Doing: doing, ID: "started-" + title[:4], Title: title, Model: model, CreatedAt: &at, Status: status}
	}
	m.showStarted([]daemon.StartedSession{
		session(2_000, "Fix the macOS build", "claude-opus-5-5", "running nix flake check", daemon.AgentStatus{Running: true}),
		session(2_001, "Review the shared canvas", "gpt-6-luna", "", daemon.AgentStatus{Idle: true}),
		session(2_002, "Rebuild the trace export on the current main branch", "openai/gpt-6-luna", "reading apps/albedo/src/albedo/records/history", daemon.AgentStatus{Running: true}),
		session(2_003, "Update the pairing helper", "claude-haiku-5-5", "", daemon.AgentStatus{BlockingReason: "waiting for a sign-in"}),
	})
	m.appendSettledEntry(transcript.Entry{Kind: transcript.EntryAssistant, ID: "started-reply", Text: "All four are going. I'll read their results as they land.", Timestamp: 3_000})
	m.refreshViewportContent()
}

const shotReply = `the footer was showing counts you can already see, so it now says when the daemon last polled.

## what changed

- ` + "`counts()`" + ` is gone; ` + "`polled()`" + ` takes the newest reading
- under a minute it reads **polled just now**

` + "```go" + `
func (m QuotaModel) polled() string {
	return "polled " + quotaSpan(age) + " ago"
}
` + "```" + `

the screen does not tick, so the age is as of the fetch.`

func init() {
	tuishots.Register("chat",
		tuishots.State{Name: "transcript", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil, shotConversation()...)
		}},
		tuishots.State{Name: "assistant-name", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.Flags.AssistantName = "Luna"
				m.rebuildSettledLines()
				m.refreshViewportContent()
			})
		}},
		tuishots.State{Name: "tier", View: renderTierChatShot},
		tuishots.State{Name: "transcript-glances", View: func(w, h int) string {
			return renderTranscriptShot(w, h, shotGlances(), shotConversation()...)
		}},
		tuishots.State{Name: "transcript-notes", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil,
				transcript.Entry{Kind: transcript.EntryUser, Speaker: "You", Text: "fan the review out to three children", Timestamp: 1},
				transcript.Entry{Kind: transcript.EntryCompacted, Strategy: "rolling", Evicted: 42, Timestamp: 2},
				transcript.Entry{Kind: transcript.EntryUser, MailKind: "result", MailAnswer: true, Speaker: "scout", Text: "done: 4 findings in /tmp/review/scout.md", Timestamp: 3},
				transcript.Entry{Kind: transcript.EntryUser, MailKind: "message", Speaker: "mallow", Text: "the linker fix is on my branch if you want it", Timestamp: 3},
				transcript.Entry{Kind: transcript.EntryNote, Text: "dawn changed work item 12 to done", Timestamp: 4},
				transcript.Entry{Kind: transcript.EntryNote, Text: "job finished on valefar (exit_code=101, 48.3s): /usr/bin/cargo test --workspace --no-fail-fast", Timestamp: 4},
				transcript.Entry{Kind: transcript.EntryNote, Text: "job finished (exit_code=0, ran 0.7s): make lint\ncell finished (status=ok, ran 31.5s): await build_all()", Timestamp: 4},
				transcript.Entry{Kind: transcript.EntryError, Text: "provider returned 529: overloaded", Timestamp: 5},
				transcript.Entry{Kind: transcript.EntryTurnEnd, Mood: transcript.MoodFailed, ElapsedMs: 8200, Tools: 2, Timestamp: 6},
				transcript.Entry{Kind: transcript.EntryUser, Speaker: "You", Text: "stop", Timestamp: 7},
				transcript.Entry{Kind: transcript.EntryTurnEnd, Mood: transcript.MoodStopped, ElapsedMs: 900, Timestamp: 8},
			)
		}},
		tuishots.State{Name: "honcho-verbose", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.Flags.Tools = true
				m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventNote, Origin: "honcho", Text: "## Explicit Observations\nPrefers narrow diffs."})
				m.rebuildSettledLines()
				m.refreshViewportContent()
			})
		}},
		tuishots.State{Name: "transcript-skills", View: func(w, h int) string {
			glances := append([]PageGlance{{Title: "skills", Rows: []PageRow{
				{ID: "research", Text: "research", Badge: new("built-in"), Tone: ToneMuted},
				{ID: "gleam-design", Text: "gleam-design", Badge: new("workspace"), Tone: ToneMuted},
			}}}, shotGlances()[:1]...)
			return renderTranscriptShot(w, h, glances, shotSkillConversation()...)
		}},
		tuishots.State{Name: "transcript-skill-only", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil, shotSkillConversation()[0], transcript.Entry{
				Kind: transcript.EntryTool, ToolName: "python", ToolTitle: "load the complexity review skill", ToolArgs: map[string]any{"code": "# load the complexity review skill\nprint(1)"}, ToolResult: `{"status":"ok","output":"ok"}`, Timestamp: 2,
				ToolTrace: &daemon.ToolTrace{Activities: []daemon.ToolActivity{shotSkill("complexity-review", "built-in", "/nix/store/albedo/priv/skills/complexity-review/SKILL.md")}},
			})
		}},
		tuishots.State{Name: "agent-turn", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil, shotAgentTurn()...)
		}},
		tuishots.State{Name: "agent-turn-verbose", View: func(w, h int) string {
			return renderAgentTurnShot(w, h, transcript.DisplayFlags{Tools: true, Thinking: true})
		}},
		tuishots.State{Name: "empty", View: func(w, h int) string {
			return renderTranscriptShot(w, h, nil)
		}},
		tuishots.State{Name: "running-transcript", View: func(w, h int) string {
			return renderChatShot(w, h, shotRunning)
		}},
		tuishots.State{Name: "queued", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				shotRunning(m)
				m.pendingUsers = []PendingUserTurn{
					{OperationID: "op-1", Text: "and check the narrow layout", At: 7, Queued: true},
					{OperationID: "op-2", Text: "then commit it", At: 8, Queued: true},
				}
			})
		}},
		tuishots.State{Name: "stopped-restored", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.TextArea.SetValue("and the narrow one too")
				m.pendingUsers = []PendingUserTurn{
					{OperationID: "op-1", Text: "and check the narrow layout", Queued: true},
					{OperationID: "op-2", Text: "then commit it", Queued: true},
				}
				m.restoreCancelled([]string{"op-1", "op-2"})
			})
		}},
		tuishots.State{Name: "composer-multiline", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.TextArea.SetValue("make the footer say when it polled\n\n- keep the counts out\n- under a minute, say just now")
			})
		}},
		tuishots.State{Name: "image-attached", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				image := daemon.ImageAttachment{MimeType: "image/png", Width: 1280, Height: 720}
				m.TextArea.SetValue("why does the footer wrap here " + m.Images.add(pastedImage{ImageAttachment: image}))
			})
		}},
		tuishots.State{Name: "clip-attached", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				image := daemon.ImageAttachment{MimeType: "image/png", Width: 1280, Height: 720}
				clip := daemon.ImageAttachment{MimeType: "audio/mpeg"}
				m.TextArea.SetValue("does the hum start before the click " + m.Images.add(pastedImage{ImageAttachment: image}) + " " + m.Images.add(pastedImage{ImageAttachment: clip}))
			})
		}},
		tuishots.State{Name: "paste-refused", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.TextArea.SetValue("what is in this recording ")
				m.AddError("Could not paste: notes.txt is not a picture or clip albedo reads")
			})
		}},
		tuishots.State{Name: "notice", View: func(w, h int) string {
			return renderChatShot(w, h, func(m *ChatModel) {
				m.AddNotice("Recovered the created session 01a172c2")
			})
		}},
	)
}

// shotRunning starts a second turn after the conversation, with a cell running.
func shotRunning(m *ChatModel) {
	m.Status = daemon.AgentStatus{Phase: &phaseTool, Running: true}
	at := int64(7)
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventUser, Text: "now make it tick once a minute", Timestamp: &at})
	m.progressAt = 7007
	m.handleStreamEvent(daemon.StreamEvent{Type: daemon.EventToolProgress, Progress: &daemon.ToolProgress{
		CallID: "p1", Name: "python", Phase: "running", Title: new("vet and test the tui package"),
		Preview: &daemon.ToolCodePreview{Text: "# vet and test the tui package\nprint(1)"},
	}})
}

// renderChatShot is the conversation with setup applied after it, laid out
// again for whatever setup put in the chrome.
func renderChatShot(width, height int, setup func(*ChatModel)) string {
	return renderSessionChatShot(&daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}, width, height, setup)
}

func renderSessionChatShot(session *daemon.Session, width, height int, setup func(*ChatModel)) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Status.Idle = true
	m.SetSize(width, height)
	for _, entry := range shotConversation() {
		m.appendSettledEntry(entry)
	}
	setup(&m)
	m.SetSize(width, height)
	return m.View()
}

func renderTierChatShot(width, height int) string {
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "accounts/fireworks/models/deepseek-v4p1-flash-1214", Provider: "nexus", Effort: "high", Tier: "ultrafast"}
	return renderSessionChatShot(session, width, height, func(*ChatModel) {})
}

func shotConversation() []transcript.Entry {
	return []transcript.Entry{
		{Kind: transcript.EntryUser, Speaker: "You", Text: "what should the quota footer say instead of the counts?", Timestamp: 1},
		{Kind: transcript.EntryThinking, Text: "the counts repeat what the rows show; freshness is what you cannot see", ElapsedMs: 4200, Timestamp: 2},
		{Kind: transcript.EntryTool, ToolName: "python", ToolTitle: "read the quota view's footer", ToolArgs: map[string]any{"code": "# read the quota view's footer\nprint(1)"}, ToolResult: `{"status":"ok","output":"done"}`, Timestamp: 3},
		{Kind: transcript.EntryTool, ToolName: "python", ToolTitle: "vet and test the tui package", ToolArgs: map[string]any{"code": "# vet and test the tui package\nprint(1)"}, ToolResult: `{"status":"ok","output":"ok"}`, ToolTrace: &daemon.ToolTrace{Activities: []daemon.ToolActivity{{Kind: "artifact", Target: "quota footer mockup", Artifact: &struct {
			ID      string `json:"id"`
			Version int64  `json:"version"`
		}{ID: "a1", Version: 1}}}}, Timestamp: 4},
		{Kind: transcript.EntryAssistant, Speaker: "albedo", Text: shotReply, Timestamp: 5},
		{Kind: transcript.EntryTurnEnd, Mood: transcript.MoodDone, ElapsedMs: 48000, Tools: 2, TokensPerSecond: 61, Timestamp: 6},
	}
}

// shotSkill is the activity of a cell that loaded a skill.
func shotSkill(name, scope, source string) daemon.ToolActivity {
	return daemon.ToolActivity{Kind: "skill", Target: name, Skill: &struct {
		Scope  string `json:"scope"`
		Source string `json:"source"`
	}{Scope: scope, Source: source}}
}

// shotSkillConversation loads one skill by slash command and another from
// a cell that also read a file.
func shotSkillConversation() []transcript.Entry {
	skill := func(name, scope string) daemon.ToolActivity {
		return shotSkill(name, scope, "/Users/dawn/proj/albedo/.agents/skills/"+name+"/SKILL.md")
	}
	return []transcript.Entry{
		{Kind: transcript.EntryUser, Speaker: "You", Text: "/research how other daemons stream zstd", Skill: &daemon.SkillLoad{Name: "research", Scope: "built-in", Source: "/nix/store/albedo/priv/skills/research/SKILL.md"}, Timestamp: 1},
		{Kind: transcript.EntryTool, ToolName: "python", ToolTitle: "load the gleam design skill and read the encoder", ToolArgs: map[string]any{"code": "# load the gleam design skill and read the encoder\nprint(1)"}, ToolResult: `{"status":"ok","output":"ok"}`, ToolTrace: &daemon.ToolTrace{Activities: []daemon.ToolActivity{
			skill("gleam-design", "workspace"),
			{Kind: "read", Target: "/Users/dawn/proj/albedo/apps/albedo/src/albedo/http/http_api.gleam"},
		}}, Timestamp: 2},
		{Kind: transcript.EntryAssistant, Speaker: "albedo", Text: "both stream through `zstd:flush` after each event; the encoder already does.", Timestamp: 3},
		{Kind: transcript.EntryTurnEnd, Mood: transcript.MoodDone, ElapsedMs: 21000, Tools: 1, TokensPerSecond: 58, Timestamp: 4},
	}
}

// shotAgentTurn is a turn an external agent ran, as its rows are stored: what
// it said before working, a tool of its own that succeeded, a cell it ran
// through albedo's python tool, a tool of its own that failed, a note that
// arrived meanwhile, and its answer.
func shotAgentTurn() []transcript.Entry {
	return []transcript.Entry{
		{Kind: transcript.EntryUser, Speaker: "You", Text: "why does the build fail?", Timestamp: 1},
		{Kind: transcript.EntryThinking, Text: "reading the entry point first, then running the suite, should show where it breaks", Timestamp: 2},
		{Kind: transcript.EntryAssistant, Speaker: "albedo", Text: "I'll read the entry point and run the tests.", Timestamp: 3},
		{Kind: transcript.EntryTool, ToolName: "read_file", ToolTitle: "Read src/main.rs", ToolArgs: map[string]any{"path": "src/main.rs"}, ToolResult: "fn main() {\n    println!(\"{}\", total(&[1, 2, 3]));\n}", ToolStatus: "completed", Timestamp: 4},
		{Kind: transcript.EntryTool, ToolName: "python", ToolTitle: "count the callers of total", ToolArgs: map[string]any{"code": "# count the callers of total\nprint(1)"}, ToolResult: `{"status":"ok","output":"1"}`, ToolStatus: "completed", Timestamp: 5},
		{Kind: transcript.EntryTool, ToolName: "run_command", ToolTitle: "Run cargo test", ToolArgs: map[string]any{"command": "cargo test"}, ToolResult: "error[E0425]: cannot find function `total` in this scope\n --> src/main.rs:2:20", ToolStatus: "failed", Timestamp: 6},
		{Kind: transcript.EntryNote, Text: "job finished (exit_code=0, ran 0.7s): make lint", Timestamp: 7},
		{Kind: transcript.EntryAssistant, Speaker: "albedo", Text: "The build fails before any test runs: `total` is called in `src/main.rs` but never defined.", Timestamp: 8},
		{Kind: transcript.EntryTurnEnd, Mood: transcript.MoodDone, ElapsedMs: 9000, Tools: 3, TokensPerSecond: 46, Timestamp: 9},
	}
}

// renderAgentTurnShot is the agent's turn under flags, with the usage its
// agent reported in the footer: tokens, and no price.
func renderAgentTurnShot(width, height int, flags transcript.DisplayFlags) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/demo", Model: "gemini-4-hydrogen", Provider: "agy"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Flags = flags
	m.Status.Idle = true
	m.SetSize(width, height)
	for _, entry := range shotAgentTurn() {
		m.appendSettledEntry(entry)
	}
	m.refreshViewportContent()
	return m.View()
}

func shotGlances() []PageGlance {
	return []PageGlance{
		{Title: "active work", Rows: []PageRow{{ID: "91", Text: "blockout review of every tui screen", Tone: ToneActive}}},
		{Title: "open work", Rows: []PageRow{{ID: "89", Text: "license-dead accounts read as no license"}, {ID: "74", Text: "hydrant per-checkout crates"}}},
		{Title: "vents", Rows: []PageRow{{ID: "21", Text: strings.Repeat("ssh master dies with its job ", 2), Tone: ToneMuted}}},
	}
}

func renderTranscriptShot(width, height int, glances []PageGlance, entries ...transcript.Entry) string {
	conn := daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil)
	session := &daemon.Session{ID: "s", Workspace: "/Users/dawn/proj/albedo", Model: "claude-opus-5-5", Provider: "claude"}
	m := NewChatModel(session, daemon.NewChatClient(conn, session.ID))
	m.Glances = glances
	m.Status.Idle = true
	m.SetSize(width, height)
	for _, entry := range entries {
		m.appendSettledEntry(entry)
	}
	m.refreshViewportContent()
	return m.View()
}

// The terms warning in every state a person sees, for the shot gallery.

func init() {
	esc := tea.KeyPressMsg{Code: tea.KeyEscape}
	tuishots.Register("terms",
		tuishots.State{Name: "first-message", View: termsMessageShot("claude")},
		tuishots.State{Name: "first-message-antigravity", View: termsMessageShot("antigravity")},
		tuishots.State{Name: "first-message-edit", View: termsMessageShot("claude", esc)},
		tuishots.State{Name: "first-message-api-key", View: termsMessageShot("claude-console")},
	)
}

// termsMessageShot sends a first message on profile, a subscription profile
// unless it is claude-console, then presses keys.
func termsMessageShot(profile string, keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		session := daemon.Session{ID: "a", Title: "upload retries", Workspace: shotHere, Model: "claude-opus-5-5", Provider: profile}
		settings := daemon.Settings{Profiles: config.Profiles{Active: profile, Providers: map[string]config.Settings{
			"claude":         {Extension: "claude", Model: "claude-opus-5-5", Protocol: "chat_completions"},
			"claude-console": {Extension: "claude", Model: "claude-opus-5-5", Protocol: "chat_completions", HasKey: true},
			"antigravity":    {Extension: "antigravity", Model: "gemini-3.5-pro", Protocol: "chat_completions"},
		}}}
		app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Settings: settings, Sessions: []daemon.Session{session}}, &session, shotHere, false, nil)
		defer app.Chat.Close()
		app.Client.Update(tea.WindowSizeMsg{Width: width, Height: height})
		app.Chat.Status.Idle = true
		for _, provider := range []string{"claude", "antigravity"} {
			terms := tuishots.Terms(provider)
			app.signIns = append(app.signIns, daemon.SignIn{ID: provider, Terms: &terms})
		}
		var cmds []tea.Cmd
		app.Chat.submitInput("refactor the upload retry loop so it backs off", &cmds)
		for _, key := range keys {
			app.Client.Update(key)
		}
		return app.Client.View().Content
	}
}

// The /cd question box and the moved session's banner and list row in every
// state a person sees, for the shot gallery.

const cdShotTarget = "vassago:/home/ana/fleet"

func init() {
	tuishots.Register("cd",
		tuishots.State{Name: "moved-banner", View: movedChatShot("", false)},
		tuishots.State{Name: "moved-attaching", View: movedChatShot("opening it on vassago…", false)},
		tuishots.State{Name: "moved-attach-failed", View: movedChatShot("could not open it on vassago (albedo home /home/ana/.albedo): the daemon on vassago did not answer: connection refused", true)},
		tuishots.State{Name: "moved-in-list", View: movedListShot},
		tuishots.State{Name: "pending-banner", View: pendingChatShot},
		tuishots.State{Name: "pending-in-list", View: pendingListShot(1)},
		tuishots.State{Name: "pending-in-list-unselected", View: pendingListShot(0)},
	)
}

func cdShotSession() daemon.Session {
	return daemon.Session{ID: "a", Title: "fleet rollout", Workspace: shotHere, Model: "claude-opus-5-5", Provider: "claude"}
}

func movedChatShot(note string, failed bool) func(width, height int) string {
	return func(width, height int) string {
		session := cdShotSession()
		session.Moved = &daemon.SessionMoved{Host: "vassago", Workspace: cdShotTarget, TransferID: "t", At: time.Unix(1_700_000_000, 0).Format(time.RFC3339)}
		m := NewChatModel(&session, daemon.NewChatClient(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), session.ID))
		defer m.Close()
		m.Status.Idle = true
		m.SetSize(width, height)
		if note != "" {
			m.attaching(note, failed)
		}
		m.refreshViewportContent()
		return m.View()
	}
}

func movedListShot(width, height int) string {
	moved := cdShotSession()
	moved.Moved = &daemon.SessionMoved{Host: "vassago", Workspace: cdShotTarget, TransferID: "t", At: time.Unix(1_700_000_000, 0).Format(time.RFC3339)}
	other := daemon.Session{ID: "b", Title: "nix shim carry fix", Workspace: shotHere, Model: "claude-opus-5-5"}
	app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{moved, other}}, nil, shotHere, false, nil)
	app.Client.Update(tea.WindowSizeMsg{Width: width, Height: height})
	app.SessionPicker.Init()
	return app.Client.View().Content
}

func pendingChatShot(width, height int) string {
	session := cdShotSession()
	session.MovePending = &daemon.SessionMovePending{TransferID: "t", Host: "vassago"}
	m := NewChatModel(&session, daemon.NewChatClient(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), session.ID))
	defer m.Close()
	m.Status.Idle = true
	m.SetSize(width, height)
	m.refreshViewportContent()
	return m.View()
}

// pendingListShot lists a session whose move waits in its checklist beside
// a moved one, so the two can be told apart, the highlight down rows from
// the first.
func pendingListShot(down int) func(width, height int) string {
	return func(width, height int) string {
		other := daemon.Session{ID: "b", Title: "nix shim carry fix", Workspace: shotHere, Model: "claude-opus-5-5"}
		pending := cdShotSession()
		pending.MovePending = &daemon.SessionMovePending{TransferID: "t", Host: "vassago"}
		moved := daemon.Session{ID: "c", Title: "bonsai cache tuning", Workspace: shotHere, Model: "claude-opus-5-5"}
		moved.Moved = &daemon.SessionMoved{Host: "vassago", Workspace: cdShotTarget, TransferID: "u", At: time.Unix(1_700_000_000, 0).Format(time.RFC3339)}
		app := NewWorkspace(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), Bootstrap{Sessions: []daemon.Session{other, pending, moved}}, nil, shotHere, false, nil)
		app.Client.Update(tea.WindowSizeMsg{Width: width, Height: height})
		app.SessionPicker.Init()
		for range down {
			app.Client.Update(tea.KeyPressMsg{Code: tea.KeyDown})
		}
		return app.Client.View().Content
	}
}

// Panel gallery and admission races that the real-daemon TUI test cannot time.

func init() {
	tuishots.Register("btw",
		tuishots.State{Name: "running", View: btwShot(func(m *ChatModel) {
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "running")
		})},
		tuishots.State{Name: "answered", View: btwShot(func(m *ChatModel) {
			answer := "Retries live in `retry.go`. The caller sets the budget, and the transport only reports the outcome."
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "answered")
			m.btw.exchange.Answer = &answer
		})},
		tuishots.State{Name: "answered-long-scrolled", View: btwShot(func(m *ChatModel) {
			answer := strings.Repeat("The retry budget is set by the caller before the transport runs.\n\nEach attempt reports its outcome, and the caller decides whether another attempt fits the budget.\n\n", 8)
			m.btw.exchange = btwExchange("how does the retry budget work?", "answered")
			m.btw.exchange.Answer = &answer
			m.btw.scroll = 6
		})},
		tuishots.State{Name: "failed", View: btwShot(func(m *ChatModel) {
			reason := "the provider returned an error"
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "failed")
			m.btw.exchange.Error = &reason
		})},
		tuishots.State{Name: "cancelled", View: btwShot(func(m *ChatModel) {
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "cancelled")
		})},
		tuishots.State{Name: "refusal", View: btwShot(func(m *ChatModel) {
			m.btw.notice = "This daemon is too old for side questions. Update the daemon, then ask again."
		})},
		tuishots.State{Name: "continue-in-flight", View: btwShot(func(m *ChatModel) {
			answer := "Retries live in `retry.go`."
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "answered")
			m.btw.exchange.Answer = &answer
			m.btw.continuing = true
		})},
		tuishots.State{Name: "continue-failed", View: btwShot(func(m *ChatModel) {
			answer := "Retries live in `retry.go`."
			m.btw.exchange = btwExchange("which file did we decide owns retries?", "answered")
			m.btw.exchange.Answer = &answer
			m.btw.continueErr = "side_question_not_found: the source has no such exchange"
		})},
	)
}

func btwExchange(question, status string) *daemon.SideQuestion {
	return &daemon.SideQuestion{ID: "q1", Question: question, Status: status, AskedAt: 1794268800000}
}

func btwShot(setup func(*ChatModel)) func(width, height int) string {
	return func(width, height int) string {
		session := daemon.Session{ID: "a", Title: "retry budget", Workspace: shotHere, Model: "claude-opus-5-5", Provider: "claude"}
		m := NewChatModel(&session, daemon.NewChatClient(daemon.NewConnection(daemon.ConnectionSnapshot{Port: 1}, nil), session.ID))
		defer m.Close()
		m.Status.Idle = true
		m.SetSize(width, height)
		m.btw.open = true
		setup(&m)
		m.refreshViewportContent()
		return m.View()
	}
}

func TestBtwEscClosesPanelWithoutInterruptingTurn(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.Status.Running = true
	m.btw.open = true
	m.btw.exchange = &daemon.SideQuestion{ID: "q1", Question: "why?", Status: "running", AskedAt: 1}
	m, cmd := m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	if m.btw.open {
		t.Fatal("esc left the panel open")
	}
	if m.Stopping || !m.Status.Running {
		t.Fatalf("esc interrupted the turn: stopping=%v running=%v", m.Stopping, m.Status.Running)
	}
	if cmd == nil {
		t.Fatal("dismissing a running question sent no cancel")
	}
}

func TestBtwUnsupportedDaemonNeverBecomesPrompt(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	var cmds []tea.Cmd
	m.submitInput("/btw which file owns retries?", &cmds)
	if len(m.pendingUsers) != 0 {
		t.Fatalf("/btw became a prompt: %d pending", len(m.pendingUsers))
	}
	if !m.btw.open || !strings.Contains(m.btw.notice, "too old") {
		t.Fatalf("refusal notice state: open=%v notice=%q", m.btw.open, m.btw.notice)
	}
	if m.TextArea.Value() != "/btw which file owns retries?" {
		t.Fatalf("refusal lost the draft: %q", m.TextArea.Value())
	}
}

func TestBtwContinueHandleIsStablePerExchange(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	answer := "retry.go"
	m.btw.exchange = &daemon.SideQuestion{ID: "q1", Question: "which file?", Status: "answered", Answer: &answer, AskedAt: 1}
	if cmd := m.btwContinueCmd(); cmd == nil {
		t.Fatal("continue sent nothing for an answered exchange")
	}
	first := m.btw.continueHandle
	if first == nil {
		t.Fatal("continue kept no handle")
	}
	if cmd := m.btwContinueCmd(); cmd != nil {
		t.Fatal("continue started twice while in flight")
	}
	// A failed attempt retries under the same session ID.
	m.btw.continuing = false
	if cmd := m.btwContinueCmd(); cmd == nil {
		t.Fatal("retry sent nothing")
	}
	if m.btw.continueHandle != first {
		t.Fatal("retry changed the continuation session ID")
	}
}

func TestBtwStaleAskResultIsIgnored(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.pending = &btwAdmission{id: "q-new"}
	m, _ = m.Update(ChatSideQuestionAskedMsg{QuestionID: "q-old", SessionID: "session", Generation: m.Generation, Result: daemon.SideQuestion{ID: "q-old", Question: "old?", Status: "running", AskedAt: 1}})
	if m.btw.exchange != nil || m.btw.pending == nil {
		t.Fatalf("stale ask result changed state: exchange=%v asking=%v", m.btw.exchange, m.btw.pending != nil)
	}
}

func TestBtwTerminalEventWinsOverAdmissionResponse(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.pending = &btwAdmission{id: "q1"}
	m.btw.open = true
	answer := "done"
	m.setSideQuestion(daemon.SideQuestion{ID: "q1", Question: "q", Status: "answered", Answer: &answer, AskedAt: 1})
	m, _ = m.Update(ChatSideQuestionAskedMsg{SessionID: m.SessionID, Generation: m.Generation, QuestionID: "q1", Result: daemon.SideQuestion{ID: "q1", Question: "q", Status: "running", AskedAt: 1}})
	if m.btw.exchange.Status != "answered" {
		t.Fatalf("terminal status overwritten: %s", m.btw.exchange.Status)
	}
}

func TestBtwDismissedAdmissionStaysHiddenAndCancels(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.pending = &btwAdmission{id: "q1"}
	m.btw.open = true
	m.dismissBtw()
	m, cmd := m.Update(ChatSideQuestionAskedMsg{SessionID: m.SessionID, Generation: m.Generation, QuestionID: "q1", Result: daemon.SideQuestion{ID: "q1", Question: "q", Status: "running", AskedAt: 1}})
	if m.btw.open || cmd == nil {
		t.Fatalf("dismiss lost: open=%v cancellation=%v", m.btw.open, cmd != nil)
	}
}

func TestBtwResetDiscardsPendingAdmission(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.pending = &btwAdmission{id: "q1"}
	m.resetSideQuestion(nil)
	m, _ = m.Update(ChatSideQuestionAskedMsg{SessionID: m.SessionID, Generation: m.Generation, QuestionID: "q1", Result: daemon.SideQuestion{ID: "q1", Question: "q", Status: "running", AskedAt: 1}})
	if m.btw.exchange != nil || m.btw.pending != nil {
		t.Fatal("late admission restored exchange cleared by reset")
	}
}

func TestBtwPanelHeaderSanitizesDynamicText(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "session", Workspace: "/work"})
	m.btw.exchange = &daemon.SideQuestion{ID: "q1", Status: "failed"}
	m.btw.continueErr = "\x1b[2Jcontinue\x07\nline two"

	head := m.btwPanelHeader(
		"\x1b]0;spoof\x07what\x08happened?\nnext line",
		"\x1b[45mboom\x1b[0m\x07\ndetail",
		60,
	)
	raw := strings.Join(head, "\n")
	for _, bad := range []string{"\x1b]0;", "\x1b[2J", "\x1b[45m", "\x07", "\x08"} {
		if strings.Contains(raw, bad) {
			t.Fatalf("btwPanelHeader leaked control sequence %q in %q", bad, raw)
		}
	}
	plain := ansi.Strip(raw)
	for _, want := range []string{"what happened?", "next line", "boom", "detail", "continue", "line two"} {
		if !strings.Contains(plain, want) {
			t.Fatalf("btwPanelHeader dropped %q:\n%s", want, plain)
		}
	}
}
