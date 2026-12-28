// These tests supply malformed content pages that a real daemon will not
// produce, so they can check cursor, entry membership, and byte-offset handling.
package daemon

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/archive"
	"albedo/cli/internal/testutil/testwire"
)

// historyEntryFixture returns a daemon-shaped history entry with the fields
// required by the decoder.
func historyEntryFixture(id, kind string, position int, tool map[string]any, content ...any) map[string]any {
	return map[string]any{
		"id": id, "kind": kind, "phase": nil, "position": position, "created_at": nil,
		"input_id": nil, "turn_id": nil, "content_complete": false,
		"content": content, "tool": tool, "checkpoint_id": nil,
	}
}

func referencePart(entry, field string, bytes int) map[string]any {
	return map[string]any{"kind": "reference", "reference": map[string]any{
		"url": "/sessions/s/history/content?entries=" + entry + ":" + field, "field": field, "bytes": bytes,
	}}
}

func textPart(text string) map[string]any { return map[string]any{"kind": "text", "text": text} }

func pagePart(entry, field string, offset int, text string, complete bool) map[string]any {
	return map[string]any{"entry_id": entry, "field": field, "offset_bytes": offset, "encoding": "utf8", "text": text, "complete": complete}
}

// batchedConnection serves a history page with referenced large fields and
// passes content requests to the test handler.
func batchedConnection(t *testing.T, content http.HandlerFunc) *Connection {
	t.Helper()
	return uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/sessions/s/history":
			image := map[string]any{"mime_type": "image/png", "width": 1, "height": 1, "original_bytes": 3, "reference": map[string]any{"url": "/sessions/s/history/u/image-0", "field": "image-0", "bytes": 3}}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"items": []any{
					historyEntryFixture("u", "user", 1, nil, textPart("inspect this image"), map[string]any{"kind": "image", "image": image}),
					historyEntryFixture("a", "assistant", 2, nil, referencePart("a", "text", 6)),
					historyEntryFixture("b", "tool", 3, map[string]any{"name": "python", "tool_call_id": "c1", "progress_call_id": nil, "status": "completed"}, map[string]any{"kind": "json", "field": "result", "value": `{"status":"ok"}`}, referencePart("b", "arguments", 15)),
				},
				"older": nil, "newer": nil, "high_water": 3,
			})
		case "/sessions/s/history/content":
			content(w, r)
		default:
			t.Errorf("unexpected request %s", r.URL)
			http.NotFound(w, r)
		}
	})
}

// writeBatchPage writes a content page and its optional continuation cursor.
func writeBatchPage(t *testing.T, w http.ResponseWriter, parts []any, next *string) {
	t.Helper()
	var nextVal any
	if next != nil {
		nextVal = *next
	}
	encoded, err := json.Marshal(map[string]any{"parts": parts, "next": nextVal})
	if err != nil {
		t.Error(err)
		return
	}
	_, _ = w.Write(append(encoded, '\n'))
}

func TestHistoryAssistantSpeakerDefaultsAndPreservesNames(t *testing.T) {
	for _, tc := range []struct {
		name    string
		content []any
		want    string
	}{
		{
			name: "ordinary", content: []any{textPart("answer")}, want: "albedo",
		},
		{
			name: "named",
			content: []any{
				textPart("answer"),
				map[string]any{"kind": "json", "field": "speaker", "value": "old persona"},
			},
			want: "old persona",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/sessions/s/history" {
					t.Errorf("unexpected request %s", r.URL)
					http.NotFound(w, r)
					return
				}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"items": []any{historyEntryFixture("a", "assistant", 1, nil, tc.content...)},
					"older": nil, "newer": nil, "high_water": 1,
				})
			})
			page, err := NewChatClient(conn, "s").History(t.Context(), 0, 10)
			if err != nil {
				t.Fatal(err)
			}
			if len(page.Events) != 1 || page.Events[0].Speaker != tc.want {
				t.Fatalf("history speaker = %+v, want %q", page.Events, tc.want)
			}
		})
	}
}

func TestBatchedContentWalkReconstructsAWholePage(t *testing.T) {
	requests := 0
	conn := batchedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		requests++
		if got := r.URL.Query().Get("entries"); got != "a:text,b:arguments" {
			t.Errorf("content request named %q, want the page's referenced entry:field selectors in order", got)
		}
		next := "piece-two"
		switch r.URL.Query().Get("next") {
		case "":
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪", false),
			}, &next)
		case "piece-two":
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 3, "月", true),
				pagePart("b", "arguments", 0, `{"x":1}        `, true),
			}, nil)
		default:
			t.Errorf("repeated content cursor %q", r.URL.Query().Get("next"))
		}
	})
	page, err := NewChatClient(conn, "s").History(t.Context(), 0, 10)
	if err != nil {
		t.Fatal(err)
	}
	if requests != 2 {
		t.Fatalf("a page of two references cost %d content requests, want one walk of two pages", requests)
	}
	if len(page.Events) != 3 {
		t.Fatalf("history produced %d events: %+v", len(page.Events), page.Events)
	}
	if page.Events[0].Type != EventUser || page.Events[0].Text != "inspect this image" || len(page.Events[0].Images) != 1 || page.Events[0].Images[0].Bytes != 3 {
		t.Fatalf("user entry lost its text or image metadata: %+v", page.Events[0])
	}
	// "albedo sessions read --json" prints these keys, whatever the wire calls them.
	var printed []map[string]any
	if encoded, err := json.Marshal(page.Events[0].Images); err != nil || json.Unmarshal(encoded, &printed) != nil {
		t.Fatalf("image metadata did not encode: %s %v", encoded, err)
	}
	if keys := slices.Sorted(maps.Keys(printed[0])); !slices.Equal(keys, []string{"bytes", "height", "mime_type", "width"}) {
		t.Fatalf("printed image keys = %q", keys)
	}
	if page.Events[1].Type != EventMessage || page.Events[1].Text != "雪月" {
		t.Fatalf("a field split across pages did not rejoin: %+v", page.Events[1])
	}
	tool := page.Events[2]
	if tool.Type != EventTool || tool.ToolName != "python" || tool.ToolStatus != "completed" || tool.ProgressCallID != "c1" || tool.ToolResult != `{"status":"ok"}` || tool.ToolArgs["x"] == nil {
		t.Fatalf("tool result kept a reference instead of its arguments: %+v", tool)
	}
}

func TestBatchedContentWalkRejectsBrokenPages(t *testing.T) {
	for _, scenario := range []struct {
		name    string
		content http.HandlerFunc
	}{
		{"offset", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪", false),
				pagePart("a", "text", 4, "月", true),
				pagePart("b", "arguments", 0, `{"x":1}        `, true),
			}, nil)
		}},
		{"incomplete", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪", false),
				pagePart("b", "arguments", 0, `{"x":1}        `, true),
			}, nil)
		}},
		{"unrequested entry", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪月", true),
				pagePart("elsewhere", "arguments", 0, `{"x":1}        `, true),
			}, nil)
		}},
		{"wrong encoding", func(w http.ResponseWriter, r *http.Request) {
			part := pagePart("a", "text", 0, "雪月", true)
			part["encoding"] = "base64"
			writeBatchPage(t, w, []any{part, pagePart("b", "arguments", 0, `{"x":1}        `, true)}, nil)
		}},
		{"field never served", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{pagePart("a", "text", 0, "雪月", true)}, nil)
		}},
		{"not JSON", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪月", true),
				pagePart("b", "arguments", 0, "not json at all", true),
			}, nil)
		}},
		{"size disagrees with reference", func(w http.ResponseWriter, r *http.Request) {
			writeBatchPage(t, w, []any{
				pagePart("a", "text", 0, "雪月", true),
				pagePart("b", "arguments", 0, `{"x":1}`, true),
			}, nil)
		}},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			conn := batchedConnection(t, scenario.content)
			if _, err := NewChatClient(conn, "s").History(t.Context(), 0, 10); err == nil {
				t.Fatal("broken content page accepted")
			}
		})
	}
}

func TestBatchedContentWalkRefusesAnOversizedPage(t *testing.T) {
	requested := make([]string, contentBatchEntries+1)
	for i := range requested {
		requested[i] = "entry-" + strings.Repeat("x", i)
	}
	conn := batchedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		t.Error("an oversized content request was sent")
		http.Error(w, "unexpected", http.StatusTeapot)
	})
	if _, err := readEntryContents(t.Context(), conn, "s", requested); err == nil {
		t.Fatal("a content walk named more entries than the route takes")
	}
	if _, err := readEntryContents(t.Context(), conn, "s", []string{strings.Repeat("x", contentEntryIDBytes+1)}); err == nil {
		t.Fatal("a content walk named an entry id longer than the route takes")
	}
}

// referenceHistory serves the shape the audit measured: a history page whose
// parts over the inline budget are references, resolved by the batched content
// walk under the daemon's own per-piece and per-page byte budgets.
func referenceHistory(entries, oversized int) (http.HandlerFunc, *atomic.Int64) {
	var requests atomic.Int64
	const fieldBytes = 60_000
	const pieceBytes = 262_144
	const pageBytes = 400_000
	body := strings.Repeat("durable transcript content ", fieldBytes/len("durable transcript content "))
	walk := func(w http.ResponseWriter, names []string, cursor string) {
		index, offset := 0, 0
		if cursor != "" {
			index, _ = strconv.Atoi(strings.Split(cursor, ":")[0])
			offset, _ = strconv.Atoi(strings.Split(cursor, ":")[1])
		}
		type benchPart struct {
			EntryID     string `json:"entry_id"`
			Field       string `json:"field"`
			Encoding    string `json:"encoding"`
			Text        string `json:"text"`
			OffsetBytes int    `json:"offset_bytes"`
			Complete    bool   `json:"complete"`
		}
		parts, used := []benchPart{}, 0
		for index < len(names) {
			end := min(len(body), offset+pieceBytes)
			piece := benchPart{
				EntryID:     names[index],
				Field:       "text",
				OffsetBytes: offset,
				Encoding:    "utf8",
				Text:        body[offset:end],
				Complete:    end == len(body),
			}
			encoded, err := json.Marshal(piece)
			if err != nil {
				panic(err)
			}
			if used > 0 && used+len(encoded) > pageBytes {
				break
			}
			parts = append(parts, piece)
			used += len(encoded)
			if end == len(body) {
				index, offset = index+1, 0
			} else {
				offset = end
			}
		}
		var next *string
		if index < len(names) {
			value := strconv.Itoa(index) + ":" + strconv.Itoa(offset)
			next = &value
		}
		if err := json.NewEncoder(w).Encode(struct {
			Next  *string     `json:"next"`
			Parts []benchPart `json:"parts"`
		}{Next: next, Parts: parts}); err != nil {
			panic(err)
		}
	}
	return func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.URL.Path == "/sessions/s/history/content" {
			walk(w, strings.Split(r.URL.Query().Get("entries"), ","), r.URL.Query().Get("next"))
			return
		}
		items := make([]string, 0, entries)
		for i := 1; i <= entries; i++ {
			id := "e" + strconv.Itoa(i)
			content := fmt.Sprintf(`{"kind":"text","text":%q}`, "short reply "+strconv.Itoa(i))
			complete := true
			if i%3 == 0 && i <= oversized {
				content = fmt.Sprintf(`{"kind":"reference","reference":{"url":"/sessions/s/history/%s","field":"text","bytes":%d}}`, id, len(body))
				complete = false
			}
			items = append(items, fmt.Sprintf(`{"id":%q,"kind":"assistant","phase":"final","position":%d,"created_at":"2026-10-21T12:00:00Z","turn_type":"user","content_complete":%t,"content":[%s],"checkpoint_id":null,"input_id":null,"turn_id":null,"tool":null}`,
				id, i, complete, content))
		}
		_, _ = fmt.Fprintf(w, `{"items":[%s],"older":null,"newer":null,"high_water":%d}`, strings.Join(items, ","), entries)
	}, &requests
}

func benchmarkConnection(b *testing.B, handler http.HandlerFunc) *Connection {
	b.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		handler(w, r)
	}))
	b.Cleanup(server.Close)
	conn, err := Attach(b.Context(), ConnectionSnapshot{Port: server.Listener.Addr().(*net.TCPAddr).Port, Token: "token", Version: ProtocolVersion}, nil)
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(conn.HTTPClient().CloseIdleConnections)
	return conn
}

// BenchmarkHistoryReferences measures opening one history page end to end:
// decoding, the batched content walk, and event projection. req/op follows the
// byte budget, not the number of references: twenty oversized entries cost the
// same few pages one oversized entry would.
func BenchmarkHistoryReferences(b *testing.B) {
	const entries = 100
	const oversized = 60
	handler, requests := referenceHistory(entries, oversized)
	conn := benchmarkConnection(b, handler)
	client := NewChatClient(conn, "s")
	b.ReportAllocs()
	b.ResetTimer()
	total := 0
	for b.Loop() {
		before := requests.Load()
		page, err := client.History(b.Context(), 0, entries)
		if err != nil {
			b.Fatal(err)
		}
		if len(page.Events) < entries {
			b.Fatalf("history lost entries: %d", len(page.Events))
		}
		total += int(requests.Load() - before)
	}
	b.ReportMetric(float64(total)/float64(b.N), "req/op")
}

// A single stored position may project several entries across a page boundary.
// Only the server's continuation knows which of those entries remain to read.
func TestHistoryWindowFollowsSplitPosition(t *testing.T) {
	const token = "next-part-2"
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if q.Get("limit") != "1" || q.Has("before") {
			t.Errorf("unexpected history window params: %v", q)
		}
		id := "tail"
		var older *string
		switch q.Get("next") {
		case "":
			older = new(token)
		case token:
			id = "head"
		default:
			t.Errorf("unexpected next cursor: %v", q)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{historyEntryFixture(id, "user", 1, nil, textPart(id))}, "older": older, "newer": nil, "high_water": 1})
	})
	client := NewChatClient(conn, "s")
	tokenIn := ""
	for _, id := range []string{"tail", "head"} {
		page, err := client.HistoryWindow(t.Context(), tokenIn, 1)
		if err != nil {
			t.Fatal(err)
		}
		if len(page.Events) != 1 || page.Events[0].EntryID != id || page.Before != 1 {
			t.Fatalf("unexpected page: %+v", page)
		}
		tokenIn = page.Older
	}
	if tokenIn != "" {
		t.Fatalf("history did not end: %q", tokenIn)
	}
}

// One durable provider row can produce multiple display entries at the same
// position. A pager that requires strictly increasing positions drops later
// entries, such as the thought or text from that row.
func TestACPHistoryKeepsCompleteDisplayGroup(t *testing.T) {
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("after") != "0" || r.URL.Query().Get("limit") != "100" {
			t.Error(r.URL)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": []any{
			historyEntryFixture("thought", "thinking", 1, nil, textPart("same")),
			historyEntryFixture("answer", "assistant", 1, nil, textPart("same")),
			historyEntryFixture("later", "assistant", 2, nil, textPart("after capture")),
		}, "older": nil, "newer": nil, "high_water": 2})
	})
	events, next, err := ACPHistory(context.Background(), conn, "s", ACPHistoryCursor{}, 1)
	if err != nil || next.Position != 1 || !next.Done {
		t.Fatal(next, err)
	}
	var messages []string
	for _, event := range events {
		if !event.Replayed || event.Position != 1 {
			t.Fatalf("expected a positioned replay row: %+v", event)
		}
		messages = append(messages, event.EntryID+":"+event.Text)
	}
	if !slices.Equal(messages, []string{"thought:same", "answer:same"}) {
		t.Fatalf("display entries through capture: %v", messages)
	}
}

// These tests inject lost acknowledgements and streams without snapshots.
// A daemon E2E cannot schedule those cases deterministically.

func TestACPSeededCursorNeedsNoSnapshot(t *testing.T) {
	conn := controlledEventsConnection(t, nil, func(_ context.Context, cmd testwire.FollowCommand, stream *testwire.FollowStream) {
		if cmd.AfterSeq == nil || *cmd.AfterSeq != 41 || cmd.AfterGeneration != generationA {
			t.Errorf("lost attachment cursor: %+v", cmd)
		}
		stream.Batch(map[string]any{"generation": generationA, "cursor": 42, "events": []any{canonicalText(42, "future")}})
	})
	client := NewChatClient(conn, "s")
	client.SeedCursor(protocol.Cursor{Sequence: 41, Generation: generationA})
	var text string
	if err := client.Stream(t.Context(), 0, func(event StreamEvent) error {
		if event.Type == EventReset {
			t.Error("unexpected snapshot")
		}
		text += event.Text
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if text != "future" {
		t.Fatal(text)
	}
}

func TestACPInputRecoversLostAckWithToken(t *testing.T) {
	var admissions, lookups atomic.Int32
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		id := strings.TrimPrefix(r.URL.Path, "/sessions/s/inputs/")
		if r.Method == http.MethodPut {
			admissions.Add(1)
			if r.Header.Get("Albedo-Attachment-Token") != testwire.AttachmentToken {
				t.Error("attachment token missing")
			}
			var body protocol.ACPPromptInputRequest
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Kind != "acp_prompt" {
				t.Errorf("wrong admission: %+v %v", body, err)
			}
			connection, _, err := w.(http.Hijacker).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			_ = connection.Close()
			return
		}
		lookups.Add(1)
		_ = json.NewEncoder(w).Encode(canonicalInput("s", id, "acp_prompt", "pending"))
	})
	handle, err := NewACPInput("s", testwire.AttachmentToken, []json.RawMessage{json.RawMessage(`{"type":"text","text":"hello"}`)}, "")
	if err != nil {
		t.Fatal(err)
	}
	result, err := SubmitOperation(t.Context(), conn, handle)
	if err != nil {
		t.Fatal(err)
	}
	if result.OperationID != handle.ID() || admissions.Load() != 1 || lookups.Load() != 1 {
		t.Fatalf("identity lost or admission replayed: %+v %d %d", result, admissions.Load(), lookups.Load())
	}
}

func quotaConnection(t *testing.T, handler http.HandlerFunc) *Connection {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(testwire.Server))
			return
		}
		handler(w, r)
	}))
	t.Cleanup(server.Close)
	conn, err := Attach(t.Context(), ConnectionSnapshot{
		Port:    server.Listener.Addr().(*net.TCPAddr).Port,
		Token:   "token",
		Version: ProtocolVersion,
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	return conn
}

func observation(seq int64, account, provider, limit string) QuotaObservation {
	return QuotaObservation{
		Sequence:   seq,
		AccountID:  account,
		Provider:   provider,
		LimitID:    limit,
		Label:      "Primary",
		Status:     "ok",
		Source:     "poll",
		ObservedAt: time.UnixMilli(seq * 1000).UTC().Format(time.RFC3339),
	}
}

func TestGetQuotaTrailPagingAndFiltering(t *testing.T) {
	since := time.Date(2026, 10, 3, 12, 0, 0, 0, time.UTC)
	var requestCount atomic.Int32

	conn := quotaConnection(t, func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if r.URL.Path != "/usage/quota/history" {
			t.Errorf("expected /usage/quota/history, got %q", r.URL.Path)
		}
		if q.Get("limit") != "200" {
			t.Errorf("expected limit=200, got %q", q.Get("limit"))
		}
		if q.Get("quota_provider") != "hyper" {
			t.Errorf("expected quota_provider=hyper, got %q", q.Get("quota_provider"))
		}
		if q.Get("quota_account") != "charm" {
			t.Errorf("expected quota_account=charm, got %q", q.Get("quota_account"))
		}
		if q.Get("quota_limit") != "primary" {
			t.Errorf("expected quota_limit=primary, got %q", q.Get("quota_limit"))
		}
		if q.Get("quota_since") != since.Format(time.RFC3339Nano) {
			t.Errorf("expected quota_since=%s, got %q", since.Format(time.RFC3339Nano), q.Get("quota_since"))
		}

		reqNum := requestCount.Add(1)
		var page protocol.QuotaPage
		switch reqNum {
		case 1:
			if q.Get("next") != "" {
				t.Errorf("expected empty next on page 1, got %q", q.Get("next"))
			}
			// Server returns newest-first: [seq 30, seq 20]
			nextCursor := "cursor-page-2"
			page = protocol.QuotaPage{
				Items: []QuotaObservation{
					observation(30, "charm", "hyper", "primary"),
					observation(20, "charm", "hyper", "primary"),
				},
				Next: &nextCursor,
			}
		case 2:
			if q.Get("next") != "cursor-page-2" {
				t.Errorf("expected next=cursor-page-2 on page 2, got %q", q.Get("next"))
			}
			// Page 2 returns seq 10, next is nil
			page = protocol.QuotaPage{
				Items: []QuotaObservation{
					observation(10, "charm", "hyper", "primary"),
				},
				Next: nil,
			}
		default:
			t.Fatalf("unexpected request number %d", reqNum)
		}

		resp := page
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	})

	results, err := GetQuotaTrail(t.Context(), conn, QuotaTrailQuery{
		Provider: "hyper",
		Account:  "charm",
		Limit:    "primary",
		Since:    since,
	})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}

	if int(requestCount.Load()) != 2 {
		t.Fatalf("expected 2 requests, made %d", requestCount.Load())
	}

	// Must be returned OLDEST FIRST: [seq 10, seq 20, seq 30]
	if len(results) != 3 {
		t.Fatalf("expected 3 results, got %d", len(results))
	}
	expectedSeqs := []int64{10, 20, 30}
	for i, exp := range expectedSeqs {
		if results[i].Sequence != exp {
			t.Errorf("result[%d] sequence: expected %d, got %d", i, exp, results[i].Sequence)
		}
	}
}

func TestGetQuotaTrailCapsAtFivePages(t *testing.T) {
	var requestCount atomic.Int32

	conn := quotaConnection(t, func(w http.ResponseWriter, r *http.Request) {
		reqNum := requestCount.Add(1)
		nextCursor := fmt.Sprintf("cursor-%d", reqNum+1)
		page := protocol.QuotaPage{
			Items: []QuotaObservation{
				observation(int64(100-reqNum), "acc", "prov", "lim"),
			},
			Next: &nextCursor,
		}

		resp := page
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	})

	results, err := GetQuotaTrail(t.Context(), conn, QuotaTrailQuery{
		Provider: "prov",
		Account:  "acc",
		Limit:    "lim",
	})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}

	// Must stop at 5 pages
	if requestCount.Load() != 5 {
		t.Fatalf("expected exactly 5 requests, got %d", requestCount.Load())
	}
	if len(results) != 5 {
		t.Fatalf("expected 5 results, got %d", len(results))
	}
	// Oldest first: sequences were [99, 98, 97, 96, 95] returned newest first,
	// so reversed should be [95, 96, 97, 98, 99].
	expectedSeqs := []int64{95, 96, 97, 98, 99}
	for i, exp := range expectedSeqs {
		if results[i].Sequence != exp {
			t.Errorf("result[%d] sequence: expected %d, got %d", i, exp, results[i].Sequence)
		}
	}
}

func TestGetQuotaTrailWithoutSinceSendsNoBound(t *testing.T) {
	conn := quotaConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Has("quota_since") {
			t.Errorf("a zero Since must not be sent, got quota_since=%q", r.URL.Query().Get("quota_since"))
		}
		resp := protocol.QuotaPage{Items: []QuotaObservation{}}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	})
	if _, err := GetQuotaTrail(t.Context(), conn, QuotaTrailQuery{Provider: "p", Account: "a", Limit: "l"}); err != nil {
		t.Fatal(err)
	}
}

// `GET /usage` takes a window, the clock its days begin on, and optionally one
// provider and one account, and answers with what a screen cannot rebuild for
// itself: the scopes the window saw and whether the lines and scopes were cut.
// Two of those rules fail silently instead of loudly, so a unit test is the
// only place that holds them. An empty `account` means the provider's rows that
// had no account; leaving it out reads every account of that provider, which
// looks like a narrower answer and is a wider one. And a list the daemon cut
// is only the busiest hundred lines or two hundred scopes, which a row count
// cannot tell from a whole list. E2E reaches neither: its fixture would need
// more than a hundred lines or two hundred scopes, and its assertions would be
// about the query rather than the screen.

// usageServer is a daemon that serves the usage capability the screen needs.
const usageServer = `{"instance_id":"instance-a","protocol":5,"state":"ready","capabilities":{"durable_inputs":1,"session_replay":2,"collection_invalidation":1,"tool_progress":1,"context":1,"catalog":1,"workspace_browsing":1,"host_probes":1,"provider_auth":1,"history_rewind":1,"storage_report":1,"usage_summary":1},"build":null,"digest":null,"extensions":[],"notices":[]}`

// usageAnswer is a summary of one day at UTC-6, one line with no account and
// two scopes, cut in both lists.
const usageAnswer = `{"generated_at":"2026-10-25T18:00:00Z","utc_offset_minutes":-360,` +
	`"days":[{"start":"2026-10-24T06:00:00Z","calls":2,"errors":1,"input_tokens":380000,"cached_input_tokens":310000,"cache_creation_tokens":0,"output_tokens":12000,"reasoning_tokens":2000}],` +
	`"lines":[{"profile":"work","provider":"claude","account":null,"model":"example-large","calls":2,"errors":1,"input_tokens":380000,"cached_input_tokens":310000,"cache_creation_tokens":0,"output_tokens":12000,"reasoning_tokens":2000}],` +
	`"scopes":[{"provider":"claude","account":null},{"provider":"responses:https://api.example.com/v1","account":"dawn@example.com"}],` +
	`"lines_truncated":true,"scopes_truncated":true}`

func usageConnection(t *testing.T, handler http.HandlerFunc) *Connection {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write([]byte(usageServer))
			return
		}
		handler(w, r)
	}))
	t.Cleanup(server.Close)
	conn, err := Attach(t.Context(), ConnectionSnapshot{
		Port:    server.Listener.Addr().(*net.TCPAddr).Port,
		Token:   "token",
		Version: ProtocolVersion,
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(conn.HTTPClient().CloseIdleConnections)
	return conn
}

func TestGetUsageSendsTheChosenScopeAndReadsWhatWasCut(t *testing.T) {
	conn := usageConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/usage" {
			t.Errorf("unexpected request %s", r.URL.Path)
		}
		q := r.URL.Query()
		if q.Get("days") != "7" {
			t.Errorf("days = %q, want 7", q.Get("days"))
		}
		if q.Get("utc_offset_minutes") != "-360" {
			t.Errorf("utc_offset_minutes = %q, want -360", q.Get("utc_offset_minutes"))
		}
		if q.Get("provider") != "claude" {
			t.Errorf("provider = %q, want claude", q.Get("provider"))
		}
		if !q.Has("account") || q.Get("account") != "" {
			t.Errorf("account = %v, want it sent as empty: that is the provider's no-account rows", q["account"])
		}
		_, _ = w.Write([]byte(usageAnswer))
	})
	account := ""
	summary, err := GetUsage(t.Context(), conn, UsageQuery{Days: 7, UTCOffsetMinutes: -360, Provider: "claude", Account: &account})
	if err != nil {
		t.Fatal(err)
	}
	if want := "2026-10-25T18:00:00Z"; summary.GeneratedAt != want {
		t.Errorf("generated_at = %s, want %s", summary.GeneratedAt, want)
	}
	if summary.UtcOffsetMinutes != -360 {
		t.Errorf("utc_offset_minutes = %d, want -360", summary.UtcOffsetMinutes)
	}
	if len(summary.Days) != 1 || summary.Days[0].Start != "2026-10-24T06:00:00Z" {
		t.Fatalf("days = %+v, want the day read at its own start", summary.Days)
	}
	if day := summary.Days[0]; day.Calls != 2 || day.Errors != 1 || day.CachedInputTokens != 310_000 {
		t.Errorf("day totals = %+v", day)
	}
	if len(summary.Lines) != 1 || summary.Lines[0].Account != nil || summary.Lines[0].Model != "example-large" {
		t.Fatalf("lines = %+v, want a null account read as none", summary.Lines)
	}
	if len(summary.Scopes) != 2 || summary.Scopes[0].Account != nil || value(summary.Scopes[1].Account) != "dawn@example.com" {
		t.Fatalf("scopes = %+v", summary.Scopes)
	}
	if !summary.LinesTruncated || !summary.ScopesTruncated {
		t.Errorf("a cut answer must say it was cut: %+v", summary)
	}
}

func TestGetUsageKeepsTheQueryInTheRangeTheDaemonAccepts(t *testing.T) {
	tests := []struct {
		name         string
		days, offset string
		query        UsageQuery
	}{
		{name: "a window the daemon counts by default", query: UsageQuery{}, days: "7", offset: "0"},
		{name: "a longer window than the daemon counts", query: UsageQuery{Days: 200, UTCOffsetMinutes: 1000}, days: "90", offset: "840"},
		{name: "a window of less than a day", query: UsageQuery{Days: -3, UTCOffsetMinutes: -1000}, days: "1", offset: "-720"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			conn := usageConnection(t, func(w http.ResponseWriter, r *http.Request) {
				q := r.URL.Query()
				if q.Get("days") != test.days || q.Get("utc_offset_minutes") != test.offset {
					t.Errorf("days=%q offset=%q, want %s and %s", q.Get("days"), q.Get("utc_offset_minutes"), test.days, test.offset)
				}
				if q.Has("provider") || q.Has("account") {
					t.Errorf("no scope was chosen, but the request asked for %v and %v", q["provider"], q["account"])
				}
				_, _ = w.Write([]byte(`{"generated_at":"2026-10-25T18:00:00Z","utc_offset_minutes":0,"days":[],"lines":[],"scopes":[],"lines_truncated":false,"scopes_truncated":false}`))
			})
			if _, err := GetUsage(t.Context(), conn, test.query); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestGetUsageRefusesAnAccountWithoutItsProvider(t *testing.T) {
	// Two providers can label accounts the same way, so an account alone names
	// nothing. It is refused here, where the caller is, rather than sent as a
	// read of every provider's account of that name.
	var asked atomic.Int32
	conn := usageConnection(t, func(w http.ResponseWriter, r *http.Request) {
		asked.Add(1)
		t.Errorf("an account without its provider must not be sent, got %s?%s", r.URL.Path, r.URL.RawQuery)
	})
	account := "dawn@example.com"
	_, err := GetUsage(t.Context(), conn, UsageQuery{Days: 7, Account: &account})
	if err == nil {
		t.Fatal("an account without its provider should be refused")
	}
	if asked.Load() != 0 {
		t.Fatalf("the daemon was asked %d times", asked.Load())
	}
}

// A long message reaches a session preview as a content reference. The
// session list and the agents view read it in full rather than failing the
// preview or showing the reference.
func TestSessionPreviewReadsReferencedMessagesInFull(t *testing.T) {
	long := strings.Repeat("long preview line ", 12000)
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/sessions/s":
			session := testwire.Session("s", testwire.GenerationA, 1)
			session["history"] = map[string]any{"items": []any{historyEntryFixture("a", "assistant", 1, nil, referencePart("a", "text", len(long)))}, "older": nil, "newer": nil, "high_water": 1}
			_ = json.NewEncoder(w).Encode(session)
		case "/sessions/s/history/content":
			writeBatchPage(t, w, []any{pagePart("a", "text", 0, long, true)}, nil)
		default:
			testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
		}
	})
	preview, err := GetSessionPreview(t.Context(), conn, "s", 16)
	if err != nil {
		t.Fatal(err)
	}
	if len(preview.Items) != 1 || preview.Items[0].Preview != long {
		t.Fatalf("preview items %d, first %d bytes; want the whole message", len(preview.Items), len(preview.Items[0].Preview))
	}
}

// Store publication can fail after commit, so reconnect must rebuild from the
// durable snapshot rather than consume incomplete canonical publication.
func TestHistoryPublicationFailureRequiresFreshSnapshot(t *testing.T) {
	client := NewChatClient(NewConnection(ConnectionSnapshot{Port: 1}, nil), "s")
	client.afterGeneration, client.afterSeq = "abcdefghijklmnopqrstuv", 7
	wire := `{"generation":"abcdefghijklmnopqrstuv","cursor":8,"events":[{"type":"error","sequence":8,"data":{"run_id":null,"code":"history_publication_failed","message":"temporarily unavailable"}}]}`
	callbacks := 0
	err := client.handleStreamBatch(context.Background(), []byte(wire), nil, func(StreamEvent) error { callbacks++; return nil })
	var failure *StreamError
	if !errors.As(err, &failure) || failure.Kind != StreamTransient || callbacks != 0 || client.afterSeq != -1 || client.afterGeneration != "" {
		t.Fatalf("publication failure did not require a fresh snapshot: error=%v callbacks=%d cursor=%s/%d", err, callbacks, client.afterGeneration, client.afterSeq)
	}
}

func TestInlineOutputBudget(t *testing.T) {
	for _, text := range []string{strings.Repeat("a", 65536), strings.Repeat("<&>", 4000), strings.Repeat("\n", 32768)} {
		output := protocol.ActiveOutput{RunID: "run", MessageID: "message", Kind: "text", Bytes: int64(len(text)), Text: &text}
		if err := validateActiveOutput("s", []protocol.ActiveOutput{output}); err != nil {
			t.Errorf("rejected valid %d-byte prefix: %v", len(text), err)
		}
	}
}

// statsFake serves the stats routes from the contract fixtures, records what
// was asked, and checks every exchange against the contract.
func statsFake(t *testing.T) (*Connection, func() []string) {
	t.Helper()
	var mu sync.Mutex
	var asked []string
	server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/server" {
			_, _ = w.Write(testwire.ServerWith("stats"))
			return
		}
		mu.Lock()
		asked = append(asked, r.Method+" "+r.URL.RequestURI())
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/stats":
			_, _ = w.Write(testwire.StatsReport)
		case r.URL.Path == "/wrapped":
			_, _ = w.Write(testwire.WrappedState)
		case strings.HasSuffix(r.URL.Path, "/seen"):
			w.WriteHeader(http.StatusNoContent)
		default:
			testwire.WriteProblem(w, http.StatusNotFound, "not_found", r.URL.Path)
		}
	}))
	return attachFake(t, server), func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), asked...)
	}
}

func TestStatsOperationsAskForTheYearOnTheClientsClock(t *testing.T) {
	conn, asked := statsFake(t)
	if !StatsSupported(conn) {
		t.Fatal("a daemon advertising stats reads as one without")
	}
	year, err := GetStats(t.Context(), conn, 2026, -300)
	if err != nil {
		t.Fatal(err)
	}
	if year.Year == nil || *year.Year != 2026 || year.Totals.TypedMessages != 7207 || len(year.Hours) != 24 || len(year.Punchcard) != 7 {
		t.Fatalf("the report was not read whole: year %v, totals %+v", year.Year, year.Totals)
	}
	if _, err = GetStats(t.Context(), conn, 0, 2000); err != nil {
		t.Fatal(err)
	}
	state, err := GetWrapped(t.Context(), conn, 2026, -300)
	if err != nil {
		t.Fatal(err)
	}
	if state.Status != WrappedReady || !state.Available || state.Seen || state.Report == nil || state.Kaomoji == nil {
		t.Fatalf("wrapped = %+v", state)
	}
	if err := MarkWrappedSeen(t.Context(), conn, 2026); err != nil {
		t.Fatal(err)
	}
	if err := ClearWrappedSeen(t.Context(), conn, 2026); err != nil {
		t.Fatal(err)
	}
	// All time sends no year, and an offset past what any clock runs is held
	// to the widest the daemon accepts.
	want := []string{
		"GET /stats?year=2026&utc_offset_minutes=-300",
		"GET /stats?utc_offset_minutes=840",
		"GET /wrapped?year=2026&utc_offset_minutes=-300",
		"PUT /wrapped/2026/seen",
		"DELETE /wrapped/2026/seen",
	}
	if got := asked(); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("asked\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

// A report the screens could not draw is refused where it is read. The
// contract already bounds these, so this fake is a plain server: the checked
// one would refuse to send them.
func TestStatsReportsAScreenCannotDrawAreRefused(t *testing.T) {
	report := func(state map[string]any) map[string]any { return state["report"].(map[string]any) }
	for name, edit := range map[string]func(map[string]any){
		"an hour too many":       func(s map[string]any) { report(s)["hours"] = append(report(s)["hours"].([]any), 0) },
		"a day it cannot read":   func(s map[string]any) { report(s)["busiest_day"].(map[string]any)["date"] = "5 november" },
		"an unknown status":      func(s map[string]any) { s["status"] = "baking" },
		"a stamp it cannot read": func(s map[string]any) { report(s)["generated_at"] = "last tuesday" },
	} {
		t.Run(name, func(t *testing.T) {
			var state map[string]any
			if err := json.Unmarshal(testwire.WrappedState, &state); err != nil {
				t.Fatal(err)
			}
			edit(state)
			body, err := json.Marshal(state)
			if err != nil {
				t.Fatal(err)
			}
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/server" {
					_, _ = w.Write(testwire.ServerWith("stats"))
					return
				}
				_, _ = w.Write(body)
			}))
			t.Cleanup(server.Close)
			_, err = GetWrapped(t.Context(), attachFake(t, server), 2026, 0)
			if _, ok := errors.AsType[*ProtocolError](err); !ok {
				t.Fatalf("read %v, want the answer refused", err)
			}
		})
	}
}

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
	if model, err := GetExportModel(ctx, conn); err != nil || model.State != "partial" || model.BytesMissing != 100 || model.BytesTotal != 305444457 || !model.Runnable || model.Owner != nil {
		t.Fatalf("model = %+v, %v", model, err)
	}
	if model, err := RemoveExportModel(ctx, conn); err != nil || model.BytesTotal != 305444457 {
		t.Fatalf("removed model = %+v, %v", model, err)
	}
	if export, err := CreateTraceExport(ctx, conn, "s", "e1", "session"); err != nil || export.State != "running" {
		t.Fatalf("create = %+v, %v", export, err)
	}
	if exports, err := ListTraceExports(ctx, conn, "s"); err != nil || len(exports) != 2 || exports[1].ID != "e1" {
		t.Fatalf("list = %+v, %v", exports, err)
	}
	export, err := GetTraceExport(ctx, conn, "e1")
	if err != nil || export.ETag != `"rev-5"` || export.ArchiveBytes != 10 || export.Omissions[0].Kind != "image" {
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
	if _, err := DownloadTraceExport(t.Context(), conn, export, path, false, nil); !errors.Is(err, archive.ErrExists) {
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
