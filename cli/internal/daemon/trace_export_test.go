// The trace export adapter's wire shapes and its archive download: the
// download must land only a whole, checked archive at the chosen path, and
// leave nothing behind when it fails, is cut off for good, or is cancelled.
package daemon

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

const exportModelJSON = `{"state":"partial","owner":null,"repository":"nekomimi-llc/egemma-pii-secrets","revision":"98eba7d519b1e639d6fb4ebbe83355d6f01a6502","bytes_missing":100,"bytes_total":305444457,"runnable":true}`

func exportJobJSON(id, state, archive string) string {
	return `{"id":"` + id + `","session_id":"s","scope":"session","state":"` + state + `","phase":null,"created_at":"2026-11-16T22:00:00Z","updated_at":"2026-11-16T22:00:01Z","first":1,"upper":40,"request_upper":7,"progress":{"done":10,"total":20},"findings":2,"lines":12,"categories":[{"category":"email","count":2}],"omissions":[{"kind":"image","count":1}],"archive":` + archive + `,"error":null,"revision":5}`
}

func TestExportRoutesSendTheirContractShapes(t *testing.T) {
	var seen []string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		line := r.Method + " " + r.URL.String() + " " + string(body)
		if match := r.Header.Get("If-Match"); match != "" {
			line += " If-Match:" + match
		}
		if r.Header.Get("Authorization") != "Bearer token" {
			t.Errorf("%s went without the daemon token", line)
		}
		seen = append(seen, line)
		switch {
		case strings.HasSuffix(r.URL.Path, "/model"):
			_, _ = io.WriteString(w, exportModelJSON)
		case r.URL.Path == "/extensions/export/sessions/s/exports" && r.Method == http.MethodGet:
			if r.URL.Query().Get("next") == "" {
				_, _ = io.WriteString(w, `{"items":[`+exportJobJSON("e2", "running", "null")+`],"next":"c1"}`)
			} else {
				_, _ = io.WriteString(w, `{"items":[`+exportJobJSON("e1", "failed", "null")+`],"next":null}`)
			}
		case r.URL.Path == "/extensions/export/sessions/s/exports":
			w.WriteHeader(http.StatusAccepted)
			_, _ = io.WriteString(w, exportJobJSON("e1", "running", "null"))
		case strings.HasSuffix(r.URL.Path, "/preview"):
			_, _ = io.WriteString(w, `{"items":[{"line":1,"offset":0,"text":"{\"kind\":\"user\"}","complete":true}],"next":null}`)
		case r.Method == http.MethodDelete:
			w.WriteHeader(http.StatusNoContent)
		case r.Method == http.MethodGet:
			w.Header().Set("ETag", `"rev-5"`)
			_, _ = io.WriteString(w, exportJobJSON("e1", "review", `{"bytes":10,"sha256":"`+strings.Repeat("a", 64)+`"}`))
		default:
			_, _ = io.WriteString(w, exportJobJSON("e1", "ready", `{"bytes":10,"sha256":"`+strings.Repeat("a", 64)+`"}`))
		}
	})
	ctx := t.Context()
	if model, err := GetExportModel(ctx, conn); err != nil || model != (ExportModel{State: "partial", Missing: 100, Total: 305444457, Runnable: true}) {
		t.Fatalf("model = %+v, %v", model, err)
	}
	if model, err := RemoveExportModel(ctx, conn); err != nil || model.Total != 305444457 {
		t.Fatalf("removed model = %+v, %v", model, err)
	}
	if export, err := CreateTraceExport(ctx, conn, "s", "e1", "session"); err != nil || export.State != "running" {
		t.Fatalf("create = %+v, %v", export, err)
	}
	if exports, err := ListTraceExports(ctx, conn, "s"); err != nil || len(exports) != 2 || exports[1].ID != "e1" {
		t.Fatalf("list = %+v, %v", exports, err)
	}
	export, err := GetTraceExport(ctx, conn, "e1")
	if err != nil || export.ETag != `"rev-5"` || export.ArchiveBytes != 10 || export.Omissions[0].Name != "image" {
		t.Fatalf("get = %+v, %v", export, err)
	}
	if page, err := GetTraceExportPreview(ctx, conn, "e1", ""); err != nil || len(page.Lines) != 1 || !page.Lines[0].Complete || page.Next != "" {
		t.Fatalf("preview = %+v, %v", page, err)
	}
	if approved, err := ApproveTraceExport(ctx, conn, "e1", export.ETag); err != nil || approved.State != "ready" {
		t.Fatalf("approve = %+v, %v", approved, err)
	}
	if _, err := CancelTraceExport(ctx, conn, "e1"); err != nil {
		t.Fatal(err)
	}
	if err := DeleteTraceExport(ctx, conn, "e1"); err != nil {
		t.Fatal(err)
	}
	want := []string{
		`GET /extensions/export/model `,
		`DELETE /extensions/export/model `,
		`POST /extensions/export/sessions/s/exports {"id":"e1","scope":"session"}`,
		`GET /extensions/export/sessions/s/exports `,
		`GET /extensions/export/sessions/s/exports?next=c1 `,
		`GET /extensions/export/exports/e1 `,
		`GET /extensions/export/exports/e1/preview `,
		`POST /extensions/export/exports/e1/approve {"reviewed":true} If-Match:"rev-5"`,
		`POST /extensions/export/exports/e1/cancel `,
		`DELETE /extensions/export/exports/e1 `,
	}
	if strings.Join(seen, "\n") != strings.Join(want, "\n") {
		t.Fatalf("requests:\n%s\nwant:\n%s", strings.Join(seen, "\n"), strings.Join(want, "\n"))
	}
}

func TestExportRepliesThatBreakTheContractAreRefused(t *testing.T) {
	for name, reply := range map[string]string{
		"unknown state":       exportJobJSON("e1", "sleeping", "null"),
		"ready, no archive":   exportJobJSON("e1", "ready", "null"),
		"another export":      exportJobJSON("e9", "review", "null"),
		"short archive sum":   exportJobJSON("e1", "review", `{"bytes":1,"sha256":"ab"}`),
		"missing omissions":   strings.Replace(exportJobJSON("e1", "review", "null"), `"omissions"`, `"other"`, 1),
		"unknown model":       strings.Replace(exportModelJSON, `"partial"`, `"sleeping"`, 1),
		"preview no complete": `{"items":[{"line":1,"offset":0,"text":"{}"}],"next":null}`,
	} {
		t.Run(name, func(t *testing.T) {
			conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) { _, _ = io.WriteString(w, reply) })
			var err error
			switch {
			case strings.Contains(name, "model"):
				_, err = GetExportModel(t.Context(), conn)
			case strings.Contains(name, "preview"):
				_, err = GetTraceExportPreview(t.Context(), conn, "e1", "")
			default:
				_, err = GetTraceExport(t.Context(), conn, "e1")
			}
			if _, invalid := errors.AsType[*ProtocolError](err); !invalid {
				t.Fatalf("accepted %s: %v", name, err)
			}
		})
	}
}

// A create whose reply is lost is asked again with the same id, which the
// daemon answers with the export that id started.
func TestCreateExportAsksAgainWithTheSameID(t *testing.T) {
	var bodies []string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		bodies = append(bodies, string(body))
		if len(bodies) == 1 {
			hijackClose(t, w)
			return
		}
		_, _ = io.WriteString(w, exportJobJSON("e1", "running", "null"))
	})
	if export, err := CreateTraceExport(t.Context(), conn, "s", "e1", "turn"); err != nil || export.ID != "e1" {
		t.Fatalf("create = %+v, %v", export, err)
	}
	if len(bodies) != 2 || bodies[0] != bodies[1] {
		t.Fatalf("asked with %q", bodies)
	}
}

func TestCreateExportRefusalKeepsItsCode(t *testing.T) {
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		testwire.WriteProblem(w, http.StatusConflict, "export_busy", "another export is running")
	})
	_, err := CreateTraceExport(t.Context(), conn, "s", "e1", "session")
	if api, ok := errors.AsType[*APIError](err); !ok || api.Code != "export_busy" {
		t.Fatalf("err = %v", err)
	}
}

// testArchive is a zip with the given entries, and the export that names it.
func testArchive(t *testing.T, names ...string) ([]byte, TraceExport) {
	t.Helper()
	var buffer bytes.Buffer
	archive := zip.NewWriter(&buffer)
	for _, name := range names {
		entry, err := archive.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = entry.Write(bytes.Repeat([]byte(name+"\n"), 4096))
	}
	if err := archive.Close(); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(buffer.Bytes())
	return buffer.Bytes(), TraceExport{ID: "e1", SessionID: "s", State: "ready", ArchiveBytes: int64(buffer.Len()), ArchiveSHA256: hex.EncodeToString(sum[:])}
}

var exportEntries = []string{"trace.jsonl", "redaction-report.json", "manifest.json"}

// serveArchive answers archive requests from data, honouring a range.
func serveArchive(w http.ResponseWriter, r *http.Request, data []byte, export TraceExport) {
	w.Header().Set("Content-Type", "application/zip")
	w.Header().Set("ETag", `"sha256-`+export.ArchiveSHA256+`"`)
	from := 0
	if spec := r.Header.Get("Range"); spec != "" && r.Header.Get("If-Range") == `"sha256-`+export.ArchiveSHA256+`"` {
		from, _ = strconv.Atoi(strings.TrimSuffix(strings.TrimPrefix(spec, "bytes="), "-"))
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", from, len(data)-1, len(data)))
		w.Header().Set("Content-Length", strconv.Itoa(len(data)-from))
		w.WriteHeader(http.StatusPartialContent)
	} else {
		w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	}
	_, _ = w.Write(data[from:])
}

// leftovers are the files in dir other than keep.
func leftovers(t *testing.T, dir string, keep ...string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, entry := range entries {
		if !slices.Contains(keep, entry.Name()) {
			names = append(names, entry.Name())
		}
	}
	return names
}

func hijackClose(t *testing.T, w http.ResponseWriter) {
	t.Helper()
	connection, _, err := http.NewResponseController(w).Hijack()
	if err != nil {
		t.Fatal(err)
	}
	_ = connection.Close()
}

func TestDownloadWritesAPrivateCheckedArchive(t *testing.T) {
	data, export := testArchive(t, exportEntries...)
	var accept, encoding string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/extensions/export/exports/e1/archive" || r.Header.Get("Authorization") != "Bearer token" {
			t.Errorf("asked %s", r.URL.Path)
		}
		accept, encoding = r.Header.Get("Accept"), r.Header.Get("Accept-Encoding")
		serveArchive(w, r, data, export)
	})
	dir := t.TempDir()
	path := filepath.Join(dir, "trace.zip")
	var last int64
	got, err := DownloadTraceExport(t.Context(), conn, export, path, false, func(done, total int64) {
		if total != export.ArchiveBytes || done < last {
			t.Errorf("progress %d of %d after %d", done, total, last)
		}
		last = done
	})
	if err != nil || got.Bytes != export.ArchiveBytes || got.Path != path || last != export.ArchiveBytes {
		t.Fatalf("download = %+v, %v (last progress %d)", got, err, last)
	}
	if accept != "application/zip" || encoding != "identity" {
		t.Fatalf("asked with Accept %q and Accept-Encoding %q", accept, encoding)
	}
	//nolint:gosec // G304: path is under this test's own directory
	saved, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(saved, data) {
		t.Fatalf("saved %d bytes, %v", len(saved), err)
	}
	if info, _ := os.Stat(path); info.Mode().Perm() != 0o600 {
		t.Fatalf("archive mode %v", info.Mode().Perm())
	}
	if extra := leftovers(t, dir, "trace.zip"); len(extra) > 0 {
		t.Fatalf("left %v behind", extra)
	}
}

// A body that breaks off resumes from the bytes already written, against
// the same archive.
func TestDownloadResumesACutOffArchive(t *testing.T) {
	data, export := testArchive(t, exportEntries...)
	var ranges []string
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		ranges = append(ranges, r.Header.Get("Range")+" "+r.Header.Get("If-Range"))
		if len(ranges) == 1 {
			w.Header().Set("Content-Type", "application/zip")
			w.Header().Set("Content-Length", strconv.Itoa(len(data)))
			_, _ = w.Write(data[:len(data)/2])
			_ = http.NewResponseController(w).Flush()
			hijackClose(t, w)
			return
		}
		serveArchive(w, r, data, export)
	})
	path := filepath.Join(t.TempDir(), "trace.zip")
	if _, err := DownloadTraceExport(t.Context(), conn, export, path, false, nil); err != nil {
		t.Fatal(err)
	}
	want := fmt.Sprintf("bytes=%d- \"sha256-%s\"", len(data)/2, export.ArchiveSHA256)
	if len(ranges) != 2 || ranges[1] != want {
		t.Fatalf("ranges %q, want second %q", ranges, want)
	}
	//nolint:gosec // G304: path is under this test's own directory
	if saved, _ := os.ReadFile(path); !bytes.Equal(saved, data) {
		t.Fatal("the resumed archive differs from the served one")
	}
}

func TestDownloadRefusalsLeaveNothingBehind(t *testing.T) {
	data, export := testArchive(t, exportEntries...)
	extra, extraExport := testArchive(t, append(exportEntries, "secrets.txt")...)
	for name, scenario := range map[string]struct {
		serve  http.HandlerFunc
		want   string
		export TraceExport
	}{
		"wrong sha256": {
			serve:  func(w http.ResponseWriter, r *http.Request) { serveArchive(w, r, data, export) },
			export: func() TraceExport { e := export; e.ArchiveSHA256 = strings.Repeat("0", 64); return e }(),
			want:   "different archive",
		},
		"corrupted bytes": {
			serve: func(w http.ResponseWriter, r *http.Request) {
				corrupt := slices.Clone(data)
				corrupt[len(corrupt)/2] ^= 0xff
				serveArchive(w, r, corrupt, export)
			},
			export: export,
			want:   "does not match the sha256",
		},
		"extra entry": {
			serve:  func(w http.ResponseWriter, r *http.Request) { serveArchive(w, r, extra, extraExport) },
			export: extraExport,
			want:   "secrets.txt",
		},
		"longer than reported": {
			serve: func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/zip")
				_, _ = w.Write(append(slices.Clone(data), 0, 0, 0))
			},
			export: export,
			want:   "longer than",
		},
		"not a zip": {
			serve: func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				_, _ = w.Write(data)
			},
			export: export,
			want:   "application/zip",
		},
		"not ready": {
			serve: func(w http.ResponseWriter, r *http.Request) {
				testwire.WriteProblem(w, http.StatusConflict, "export_not_ready", "approve the export first")
			},
			export: export,
			want:   "approve the export first",
		},
		"always cut off": {
			serve: func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/zip")
				w.Header().Set("Content-Length", strconv.Itoa(len(data)))
				_, _ = w.Write(data[:10])
				_ = http.NewResponseController(w).Flush()
				hijackClose(t, w)
			},
			export: export,
			want:   "stopped after",
		},
	} {
		t.Run(name, func(t *testing.T) {
			conn := uncheckedConnection(t, scenario.serve)
			dir := t.TempDir()
			_, err := DownloadTraceExport(t.Context(), conn, scenario.export, filepath.Join(dir, "trace.zip"), false, nil)
			if err == nil || !strings.Contains(err.Error(), scenario.want) {
				t.Fatalf("err = %v, want %q", err, scenario.want)
			}
			if strings.Contains(err.Error(), "token") {
				t.Fatalf("the error names the daemon token: %v", err)
			}
			if left := leftovers(t, dir); len(left) > 0 {
				t.Fatalf("left %v behind", left)
			}
		})
	}
}

func TestDownloadKeepsAFileItWasNotToldToReplace(t *testing.T) {
	data, export := testArchive(t, exportEntries...)
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) { serveArchive(w, r, data, export) })
	dir := t.TempDir()
	path := filepath.Join(dir, "trace.zip")
	if err := os.WriteFile(path, []byte("mine"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := DownloadTraceExport(t.Context(), conn, export, path, false, nil); !errors.Is(err, ErrArchiveExists) {
		t.Fatalf("err = %v", err)
	}
	//nolint:gosec // G304: path is under this test's own directory
	if kept, _ := os.ReadFile(path); string(kept) != "mine" {
		t.Fatal("the existing file was overwritten")
	}
	if left := leftovers(t, dir, "trace.zip"); len(left) > 0 {
		t.Fatalf("left %v behind", left)
	}
	if _, err := DownloadTraceExport(t.Context(), conn, export, path, true, nil); err != nil {
		t.Fatal(err)
	}
	//nolint:gosec // G304: path is under this test's own directory
	if saved, _ := os.ReadFile(path); !bytes.Equal(saved, data) {
		t.Fatal("replace kept the old file")
	}
}

func TestDownloadCancelLeavesNothingBehind(t *testing.T) {
	data, export := testArchive(t, exportEntries...)
	release := make(chan struct{})
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/zip")
		w.Header().Set("Content-Length", strconv.Itoa(len(data)))
		_, _ = w.Write(data[:100])
		_ = http.NewResponseController(w).Flush()
		select {
		case <-release:
		case <-r.Context().Done():
		}
	})
	defer close(release)
	ctx, cancel := context.WithCancel(t.Context())
	dir := t.TempDir()
	var calls atomic.Int32
	_, err := DownloadTraceExport(ctx, conn, export, filepath.Join(dir, "trace.zip"), false, func(done, _ int64) {
		if done > 0 && calls.Add(1) == 1 {
			cancel()
		}
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v", err)
	}
	if left := leftovers(t, dir); len(left) > 0 {
		t.Fatalf("left %v behind", left)
	}
}

func TestDownloadRefusesAnArchiveOverTheLimitUnasked(t *testing.T) {
	_, export := testArchive(t, exportEntries...)
	asked := false
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) { asked = true })
	saved := archiveLimit
	archiveLimit = export.ArchiveBytes - 1
	t.Cleanup(func() { archiveLimit = saved })
	if _, err := DownloadTraceExport(t.Context(), conn, export, filepath.Join(t.TempDir(), "trace.zip"), false, nil); err == nil || asked {
		t.Fatalf("err = %v, asked %v", err, asked)
	}
	unapproved := export
	unapproved.State = "review"
	archiveLimit = saved
	if _, err := DownloadTraceExport(t.Context(), conn, unapproved, filepath.Join(t.TempDir(), "trace.zip"), false, nil); err == nil || asked {
		t.Fatalf("an unapproved export downloaded: %v", err)
	}
}

func TestArchivePathResolvesWhatThePersonTyped(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	if path, exists, err := ArchivePath("~/trace.zip"); err != nil || exists || path != filepath.Join(home, "trace.zip") {
		t.Fatalf("~ path = %q %v %v", path, exists, err)
	}
	if err := os.WriteFile(filepath.Join(home, "old.zip"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, exists, err := ArchivePath(filepath.Join(home, "old.zip")); err != nil || !exists {
		t.Fatalf("existing = %v %v", exists, err)
	}
	for _, refused := range []string{"", home, filepath.Join(home, "missing", "trace.zip")} {
		if _, _, err := ArchivePath(refused); err == nil {
			t.Fatalf("accepted %q", refused)
		}
	}
}
