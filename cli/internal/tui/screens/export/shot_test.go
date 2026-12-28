// Gallery states of the /export screen; TestShotGallery/export draws them.
package export

import (
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/tuishots"
)

const modelBytes = 305_444_457

var (
	enter = tea.KeyPressMsg{Code: tea.KeyEnter}
	esc   = tea.KeyPressMsg{Code: tea.KeyEscape}
	down  = tea.KeyPressMsg{Code: tea.KeyDown}
	ctrlD = tea.KeyPressMsg{Code: 'd', Mod: tea.ModCtrl}
)

func localReady() daemon.ExportModel {
	return daemon.ExportModel{State: "ready", Owner: new("albedo"), BytesTotal: modelBytes, Runnable: true}
}

func localMissing(missing int64) daemon.ExportModel {
	return daemon.ExportModel{State: "partial", BytesMissing: missing, BytesTotal: modelBytes, Runnable: true}
}

func exportIn(state string) daemon.TraceExport {
	e := daemon.TraceExport{
		ID: "019a8f3c-2b00-7000-8000-000000000001", SessionID: "s", Scope: "session", State: state,
		CreatedAt: time.Date(2026, 12, 26, 9, 30, 0, 0, time.Local),
	}
	if state == "review" || state == "ready" {
		e.ETag, e.ArchiveSHA256, e.ArchiveBytes, e.Lines, e.Findings = `"5"`, strings.Repeat("a", 64), 48_213, 132, 9
		e.Categories = []protocol.ExportCategoryCount{{Category: "secret_token", Count: 3}, {Category: "email", Count: 4}, {Category: "person", Count: 2}}
		e.Omissions = []protocol.ExportOmissionCount{{Kind: "encrypted_reasoning", Count: 12}, {Kind: "image", Count: 1}}
	}
	return e
}

func inPhase(phase string, done, total int64) daemon.TraceExport {
	e := exportIn("running")
	e.Phase, e.Done, e.Total = phase, done, total
	return e
}

func failedWith(code, detail string) daemon.TraceExport {
	e := exportIn("failed")
	e.ErrorCode, e.Error = code, detail
	return e
}

func copyPage(from, rows int, next string) daemon.ExportPreview {
	page := daemon.ExportPreview{Next: next}
	for i := range rows {
		text := `{"kind":"tool","name":"bash","output":"ok, deployed to staging and checked the health endpoint twice"}`
		if i%5 == 2 {
			text = `{"kind":"user","text":"deploy with [REDACTED:secret_token#1] and mail [REDACTED:email#2] when it is up"}`
		}
		page.Lines = append(page.Lines, daemon.ExportPreviewLine{Text: text, Line: int64(from + i), Complete: true})
	}
	return page
}

// loaded is the screen with local and exports read.
func loaded(width, height int, local daemon.ExportModel, exports ...daemon.TraceExport) Model {
	m := New(nil, "s")
	m.SetSize(width, height)
	m, _ = m.Update(loadedMsg{Gen: m.Generation, Local: local, Exports: exports})
	return m
}

// opened is the screen inside e, with the first page of a readable copy.
func opened(width, height int, e daemon.TraceExport, keys ...tea.Msg) Model {
	m := loaded(width, height, localReady(), e)
	m.openExport(e)
	m, _ = m.Update(readMsg{Gen: m.open.gen, Export: e})
	if m.open.readable() {
		m, _ = m.Update(previewMsg{Gen: m.open.gen, Page: copyPage(1, 60, "c1")})
	}
	m.View()
	return press(m, keys...)
}

func press(m Model, keys ...tea.Msg) Model {
	for _, key := range keys {
		m, _ = m.Update(key)
	}
	return m
}

func init() {
	list := func(local daemon.ExportModel, exports []daemon.TraceExport, keys ...tea.Msg) func(int, int) string {
		return func(w, h int) string {
			m := press(loaded(w, h, local, exports...), keys...)
			return m.View()
		}
	}
	open := func(e daemon.TraceExport, keys ...tea.Msg) func(int, int) string {
		return func(w, h int) string { m := opened(w, h, e, keys...); return m.View() }
	}
	disk := failedWith("disk_full", "the disk is full")
	disk.BytesNeeded, disk.BytesFree = modelBytes, 120_000_000
	past := []daemon.TraceExport{exportIn("review"), exportIn("ready"), failedWith("interrupted", "interrupted"), exportIn("cancelled")}
	for i := range past {
		past[i].ID = fmt.Sprint("e", i)
	}
	cached := localReady()
	cached.Owner = new("hugging_face")
	off := localMissing(modelBytes)
	off.Runnable = false
	tuishots.Register("export",
		tuishots.State{Name: "first-time", View: list(localMissing(modelBytes), nil)},
		tuishots.State{Name: "half-downloaded", View: list(localMissing(134_000_000), nil)},
		tuishots.State{Name: "cached-model", View: list(cached, nil)},
		tuishots.State{Name: "not-runnable", View: list(off, nil)},
		tuishots.State{Name: "past-exports", View: list(localReady(), past, down, down)},
		tuishots.State{Name: "past-failed", View: list(localReady(), past, down, down, down, down)},
		tuishots.State{Name: "remove-model", View: list(localReady(), nil, down, down, ctrlD)},
		tuishots.State{Name: "busy", View: func(w, h int) string {
			m := press(loaded(w, h, localReady()), enter)
			m, _ = m.Update(changedMsg{Gen: m.Generation, Err: &daemon.APIError{StatusCode: 409, Code: "export_busy"}})
			return m.View()
		}},
		tuishots.State{Name: "loading", View: func(w, h int) string {
			m := New(nil, "s")
			m.SetSize(w, h)
			return m.View()
		}},
		tuishots.State{Name: "load-failed", View: func(w, h int) string {
			m := New(nil, "s")
			m.SetSize(w, h)
			m, _ = m.Update(loadedMsg{Gen: m.Generation, Err: errors.New("daemon connection unavailable")})
			return m.View()
		}},
		tuishots.State{Name: "downloading", View: open(inPhase("downloading", 171_000_000, modelBytes))},
		tuishots.State{Name: "scanning", View: open(inPhase("scanning", 41_200, 96_000))},
		tuishots.State{Name: "download-stopped", View: open(failedWith("download_stopped", "the download stopped"))},
		tuishots.State{Name: "disk-full", View: open(disk)},
		tuishots.State{Name: "cancelled", View: open(exportIn("cancelled"))},
		tuishots.State{Name: "review", View: open(exportIn("review"))},
		tuishots.State{Name: "review-next", View: open(exportIn("review"), tea.KeyPressMsg{Code: tea.KeyTab})},
		tuishots.State{Name: "approve", View: open(exportIn("review"), enter)},
		tuishots.State{Name: "save-path", View: func(w, h int) string {
			m := opened(w, h, exportIn("ready"), enter)
			m.open.path.SetValue("~/Downloads/albedo-trace.zip")
			return m.View()
		}},
		tuishots.State{Name: "saving", View: func(w, h int) string {
			m := opened(w, h, exportIn("ready"))
			m.open.transfer, m.open.target = &transfer{}, "/tmp/albedo-trace.zip"
			m.open.transfer.total.Store(100)
			m.open.transfer.done.Store(40)
			return m.View()
		}},
		tuishots.State{Name: "saved", View: func(w, h int) string {
			m := opened(w, h, exportIn("ready"))
			m, _ = m.Update(savedMsg{Gen: m.open.gen, Result: daemon.ArchiveDownload{Path: "/tmp/albedo-trace.zip", Bytes: 48_213}})
			return m.View()
		}},
	)
}

func (m *Model) View() string                        { return m.Page().Render(m.Width, m.Height, chrome.PageChrome()) }
func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
