package export

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"

	"albedo/cli/internal/daemon"
)

// polled replaces the screen's clock and counts the polls it asks for.
func polled(m *Model) *int {
	n := new(int)
	m.Tick = func(time.Duration, func(time.Time) tea.Msg) tea.Cmd { *n++; return nil }
	return n
}

func TestEnterSaysWhatItDownloads(t *testing.T) {
	for missing, want := range map[int64]string{
		0:           "redact and preview",
		134_000_000: "finish download and redact · 134 MB",
		modelBytes:  "download model and redact · 305 MB",
	} {
		m := loaded(120, 30, localMissing(missing))
		if frame := m.View(); !strings.Contains(frame, want) {
			t.Errorf("missing %d: no %q in\n%s", missing, want, frame)
		}
	}
}

func TestStartingOpensTheExportAndFollowsIt(t *testing.T) {
	m := loaded(120, 30, localMissing(modelBytes))
	polls := polled(&m)
	m = press(m, enter)
	if !m.Saving {
		t.Fatal("enter did not start an export")
	}
	e := inPhase("downloading", 0, modelBytes)
	m, _ = m.Update(changedMsg{Gen: m.Generation, Open: &e})
	m, _ = m.Update(readMsg{Gen: m.open.gen, Export: e})
	if *polls != 1 {
		t.Fatalf("polled %d times", *polls)
	}
	m = press(m, esc)
	if m.open != nil {
		t.Fatal("esc kept the export open")
	}
	if frame := m.View(); !strings.Contains(frame, "open the running export") {
		t.Fatalf("offered another export while one runs:\n%s", frame)
	}
	if m = press(m, enter); m.Saving || m.open == nil {
		t.Fatal("enter did not go back to the running export")
	}
}

func TestComingBackGoesToTheRunningExport(t *testing.T) {
	m := loaded(120, 30, localReady(), exportIn("ready"), inPhase("scanning", 1, 2))
	if m.open == nil || m.open.export.State != "running" {
		t.Fatal("a running export was not opened")
	}
}

func TestABuildThatCannotRunModelsStartsNothing(t *testing.T) {
	local := localMissing(modelBytes)
	local.Runnable = false
	m := press(loaded(120, 30, local), enter)
	if m.Saving || m.Error != notRunnable {
		t.Fatalf("saving %v, error %q", m.Saving, m.Error)
	}
}

func TestApprovalIsAskedAndLeadsToThePath(t *testing.T) {
	m := opened(120, 30, exportIn("review"), enter)
	if m.confirm.What != askApprove || m.Saving {
		t.Fatal("enter approved without asking")
	}
	m = press(m, enter)
	if !m.Saving {
		t.Fatal("the yes sent nothing")
	}
	ready := exportIn("ready")
	m, _ = m.Update(changedMsg{Gen: m.Generation, Open: &ready, Approved: true})
	if m.open.path == nil || !strings.HasSuffix(m.open.path.Value(), ready.ID+".zip") {
		t.Fatal("approval did not ask where to save")
	}
}

// An approval is for the bytes that were read, so other bytes are read anew.
func TestAChangedCopyIsReviewedFromTheStart(t *testing.T) {
	m := opened(120, 30, exportIn("review"), tea.KeyPressMsg{Code: tea.KeyPgDown})
	other := exportIn("review")
	other.ArchiveSHA256 = strings.Repeat("b", 64)
	m, cmd := m.Update(readMsg{Gen: m.open.gen, Export: other})
	if m.Error != changedCopy || len(m.open.pages) != 0 || m.open.top != 0 || cmd == nil {
		t.Fatalf("error %q, %d pages, top %d", m.Error, len(m.open.pages), m.open.top)
	}
	if m = press(m, enter); m.confirm.Asking() {
		t.Fatal("offered approval before the new copy was read")
	}
}

// Paging holds a bounded window without moving the lines on screen.
func TestPagingKeepsThePlace(t *testing.T) {
	m := opened(100, 24, exportIn("review"))
	for index := 1; index <= 6; index++ {
		for m.open.fetching != index {
			m = press(m, tea.KeyPressMsg{Code: tea.KeyPgDown})
		}
		before := m.open.wrapped()[m.open.top].row
		m, _ = m.Update(previewMsg{Gen: m.open.gen, Index: index, Page: copyPage(1+60*index, 60, "c")})
		if after := m.open.wrapped()[m.open.top].row; after != before {
			t.Fatalf("page %d moved the screen from row %d to %d", index, before, after)
		}
		if len(m.open.pages) > windowPages {
			t.Fatalf("holds %d pages", len(m.open.pages))
		}
	}
	for m.open.fetching != m.open.first-1 {
		m = press(m, tea.KeyPressMsg{Code: tea.KeyPgUp})
	}
	index := m.open.fetching
	before := m.open.wrapped()[m.open.top].row
	m, _ = m.Update(previewMsg{Gen: m.open.gen, Index: index, Page: copyPage(1+60*index, 60, "c")})
	if after := m.open.wrapped()[m.open.top].row; after != before {
		t.Fatalf("paging back moved the screen from row %d to %d", before, after)
	}
}

func TestTabGoesToTheNextRedaction(t *testing.T) {
	m := opened(120, 20, exportIn("review"), tea.KeyPressMsg{Code: tea.KeyTab})
	if line := m.open.wrapped()[m.open.top]; !line.marked || line.row != 3 {
		t.Fatalf("landed on row %d", line.row)
	}
}

func TestEscStopsASave(t *testing.T) {
	m := opened(120, 30, exportIn("ready"))
	ctx, cancel := context.WithCancel(t.Context())
	m.open.transfer = &transfer{cancel: cancel}
	m = press(m, esc)
	if ctx.Err() == nil || m.open == nil {
		t.Fatal("esc did not stop the save, or left the export")
	}
	m, _ = m.Update(savedMsg{Gen: m.open.gen, Err: context.Canceled})
	if m.open.transfer != nil || !strings.Contains(m.Notice, "nothing was saved") {
		t.Fatalf("notice %q", m.Notice)
	}
}

func TestOnlyAlbedosOwnModelCanBeRemoved(t *testing.T) {
	m := press(loaded(120, 30, localReady()), down, down, ctrlD)
	if m.confirm.What != askRemove {
		t.Fatal("ctrl+d did not ask to remove albedo's model")
	}
	cached := localReady()
	cached.Owner = new("hugging_face")
	if m = press(loaded(120, 30, cached), down, down, ctrlD); m.confirm.Asking() {
		t.Fatal("offered to remove the Hugging Face cache's model")
	}
}

func TestAStoppedDownloadResumes(t *testing.T) {
	m := opened(120, 30, failedWith("download_stopped", "stopped"))
	if frame := m.View(); !strings.Contains(frame, "resume") {
		t.Fatalf("no resume in\n%s", frame)
	}
	if m = press(m, enter); !m.Saving {
		t.Fatal("enter did not start again")
	}
}

func TestFailuresAreWorded(t *testing.T) {
	if got := failure(&daemon.APIError{StatusCode: 404}); !strings.Contains(got, "/extensions") {
		t.Errorf("404: %q", got)
	}
	if got := failure(errors.New("plain")); got != "plain" {
		t.Errorf("plain: %q", got)
	}
	if got := problem(failedWith("worker_failed", "the redaction worker stopped")); got != "The redaction worker stopped." {
		t.Errorf("detail: %q", got)
	}
}

func TestControlCharactersCannotMoveTheTerminal(t *testing.T) {
	lines := wrapRows([]daemon.ExportPreviewLine{{Text: "a\x1b[2Jb\nc", Line: 1}}, 80)
	if len(lines) != 1 || strings.Contains(lines[0].text, "\x1b[2J") {
		t.Fatalf("lines = %+v", lines)
	}
}
