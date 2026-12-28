package page

import (
	"encoding/json"
	"errors"
	"testing"

	"albedo/cli/internal/terminalclient/chrome"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/testutil/tuishots"

	tea "charm.land/bubbletea/v2"
)

// pagesDoc is a page with rows in two badges, one with detail, and actions
// that cover a text, a secret, a choice and a confirmed chord.
func pagesDoc() *PageDocument {
	text := []daemon.FormField{{Name: "text", Label: "text", Type: "text", Required: true}}
	return &PageDocument{
		Title:   "work",
		Summary: "2 open · 2 resolved",
		Empty:   "no work items yet",
		Rows: []PageRow{
			{ID: "12", Text: "fix the webhook retry", Badge: new("open"), Tone: ToneWarning},
			{ID: "13", Text: "ship the picker", Badge: new("open"), Tone: ToneActive},
			{ID: "7", Text: "stale binary", Badge: new("resolved"), Tone: ToneMuted},
			{
				ID: "3", Text: "ruff not on PATH", Badge: new("resolved"), Tone: ToneMuted,
				Detail: new("ruff is missing from PATH; the binary lives in pre-commit's env.\n\nsuggestion: document the canonical invocation"),
			},
		},
		Actions: []PageAction{
			{ID: "add", KeyboardHint: new("ctrl+o"), Label: "add", Fields: text},
			{ID: "edit", KeyboardHint: new("ctrl+e"), Label: "edit", Row: true, Fields: text},
			{ID: "delete", KeyboardHint: new("ctrl+d"), Label: "delete", Row: true, Confirmation: new("Remove this work item?")},
			{ID: "toggle", KeyboardHint: new("ctrl+t"), Label: "done", Row: true, Fields: []daemon.FormField{{Name: "done", Label: "done", Type: "boolean"}}},
			{ID: "secret", KeyboardHint: new("ctrl+g"), Label: "new secret", Row: true, Fields: []daemon.FormField{{Name: "secret", Label: "replacement", Type: "secret", Required: true}}},
		},
	}
}

func pagesModel(width, height int, doc *PageDocument) Model {
	m := New(nil, "s", "/work")
	m.SetSize(width, height)
	m.setDoc(doc)
	m.Busy = false
	return m
}

// pagesChord is a ctrl chord press, the way actions are reached.
func pagesChord(letter rune) tea.KeyPressMsg {
	return tea.KeyPressMsg{Code: letter, Mod: tea.ModCtrl}
}

func pagesShot(keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		m := pagesModel(width, height, pagesDoc())
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// pagesDocShot draws a page whose document change made, after keys.
func pagesDocShot(change func(*PageDocument), keys ...tea.Msg) func(width, height int) string {
	return func(width, height int) string {
		doc := pagesDoc()
		change(doc)
		m := pagesModel(width, height, doc)
		for _, key := range keys {
			m, _ = m.Update(key)
		}
		return m.View()
	}
}

// pagesStatusField is a choice of four, more than fit on one narrow line.
func pagesStatusField() daemon.FormField {
	var field daemon.FormField
	raw := `{"name": "status", "label": "status", "type": "choice", "required": true, "choices": [
		{"label": "open", "value": "open"}, {"label": "in progress", "value": "active"},
		{"label": "blocked", "value": "blocked"}, {"label": "done", "value": "done"}, {"label": "cancelled", "value": "cancelled"}]}`
	if err := json.Unmarshal([]byte(raw), &field); err != nil {
		panic(err)
	}
	return field
}

func init() {
	down := tea.KeyPressMsg{Code: tea.KeyDown}
	enter := tea.KeyPressMsg{Code: tea.KeyEnter}
	tuishots.Register("pages",
		tuishots.State{Name: "list", View: pagesShot()},
		tuishots.State{Name: "jobs-nested", View: func(width, height int) string {
			doc := &PageDocument{
				Title:   "jobs",
				Summary: "2 background jobs running",
				Empty:   "no background jobs running",
				Rows: []PageRow{
					{
						ID:   "s/call-1",
						Text: "watch CI pipelines for 22b97eb1 and 03d1d869 · 26 min",
						Tone: ToneActive,
						Detail: new("running 26 min · cell\n↳ cargo test --release --locked · running 3 min\n\n" +
							"(・ω・)ﾉ waiting for output…\n\n" +
							"```python\n# watch CI pipelines for 22b97eb1 and 03d1d869\nimport asyncio\nchild = run(\"cargo\", \"test\", \"--release\", \"--locked\")\nfor attempt in range(30):\n    await asyncio.sleep(20)\n```"),
					},
					{
						ID:     "job-2",
						Text:   "  └ cargo test --release --locked · pid 4201 · 3 min",
						Tone:   ToneActive,
						Detail: new("running 3 min · command · pid 4201"),
					},
					{
						ID:     "job-3",
						Text:   "nix develop -c npm --prefix web run check · pid 4188 · 4 min",
						Tone:   ToneActive,
						Detail: new("running 4 min · command · pid 4188"),
					},
				},
				Actions: []PageAction{
					{ID: "stop", KeyboardHint: new("ctrl+x"), Label: "stop", Row: true, Confirmation: new("Stop this background job?")},
				},
			}
			m := New(nil, "s", "/jobs")
			m.SetSize(width, height)
			m.setDoc(doc)
			m.Busy = false
			return m.View()
		}},
		tuishots.State{Name: "filtering", View: pagesShot(tuishots.Typed("ruff")...)},
		tuishots.State{Name: "no-match", View: pagesShot(tuishots.Typed("zzz")...)},
		tuishots.State{Name: "row-detail", View: pagesShot(down, down, down)},
		tuishots.State{Name: "confirm", View: pagesShot(pagesChord('d'))},
		tuishots.State{Name: "text-prompt", View: pagesShot(pagesChord('o'))},
		tuishots.State{Name: "secret-prompt", View: pagesShot(down, down, down, pagesChord('g'), tea.KeyPressMsg{Code: 's', Text: "s"})},
		tuishots.State{Name: "choice-prompt", View: pagesShot(down, pagesChord('t'))},
		tuishots.State{Name: "actions-menu", View: pagesShot(pagesChord('a'))},
		tuishots.State{Name: "busy", View: func(width, height int) string {
			m := pagesModel(width, height, pagesDoc())
			m.Busy = true
			return m.View()
		}},
		tuishots.State{Name: "notice", View: func(width, height int) string {
			m := pagesModel(width, height, pagesDoc())
			m.Notice = "added: write the release notes"
			return m.View()
		}},
		tuishots.State{Name: "error", View: func(width, height int) string {
			m := pagesModel(width, height, pagesDoc())
			m.Error = "daemon refused the change"
			return m.View()
		}},
		tuishots.State{Name: "no-detail", View: pagesDocShot(func(doc *PageDocument) { doc.Rows[3].Detail = nil })},
		tuishots.State{Name: "second-field", View: pagesDocShot(func(doc *PageDocument) {
			doc.Actions[0].Fields = append(doc.Actions[0].Fields, daemon.FormField{Name: "notes", Label: "notes", Type: "text", Description: "what done looks like"})
		}, append(append([]tea.Msg{pagesChord('o')}, tuishots.Typed("write the release notes")...), enter)...)},
		tuishots.State{Name: "choice-many", View: pagesDocShot(func(doc *PageDocument) {
			doc.Actions[3].Fields = []daemon.FormField{pagesStatusField()}
		}, down, pagesChord('t'))},
		tuishots.State{Name: "long-row", View: pagesDocShot(func(doc *PageDocument) {
			doc.Rows[0].Text = "fix the webhook retry so a 502 from the receiver backs off instead of hammering it every second until the queue drains"
		})},
		tuishots.State{Name: "prompt-error", View: pagesShot(pagesChord('o'), enter)},
		tuishots.State{Name: "empty", View: func(width, height int) string {
			doc := pagesDoc()
			doc.Rows = nil
			m := pagesModel(width, height, doc)
			return m.View()
		}},
		tuishots.State{Name: "loading", View: func(width, height int) string {
			m := New(nil, "s", "/work")
			m.SetSize(width, height)
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(width, height int) string {
			m := New(nil, "s", "/work")
			m.SetSize(width, height)
			m, _ = m.Update(pageLoadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
	)
}

func (m *Model) View() string                        { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
