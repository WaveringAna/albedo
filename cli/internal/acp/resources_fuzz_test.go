package acp

import (
	"encoding/json"
	"io"
	"net/url"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"

	sdk "github.com/coder/acp-go-sdk"
)

// FuzzResourcePath fuzzes resourcePath across adversarial file:// and
// non-file URIs, NUL bytes, percent-encoding, query/fragment injection,
// remote hosts, and opaque forms.
func FuzzResourcePath(f *testing.F) {
	seeds := []string{
		"",
		"/",
		"/etc/passwd",
		"relative/path.go",
		"file:///etc/passwd",
		"file://localhost/etc/passwd",
		"file://LOCALHOST/etc/passwd",
		"FILE:///tmp/test%20file.txt",
		"file:///tmp/null%00byte",
		"file:///tmp/\x00byte",
		"file://remote-host/etc/passwd",
		"file://user@localhost/etc/passwd",
		"file:///tmp/a?query=1",
		"file:///tmp/a?",
		"file:///tmp/a#fragment",
		"file:///tmp/a#",
		"file:relative/path",
		"file://",
		"file:///",
		"file:///%zz",
		"https://example.com/doc?a=1#top",
		"http://127.0.0.1:8080/x",
		"mailto:user@example.com",
		"custom+scheme://host/path",
		"https://example.com/\x00bad",
		"://missing-scheme",
		"\xff\xfe://invalid-utf8",
	}
	for _, s := range seeds {
		f.Add(s)
	}

	f.Fuzz(func(t *testing.T, uri string) {
		if len(uri) > 4096 {
			return
		}
		path, isFile, err := resourcePath(uri)

		if strings.ContainsRune(uri, 0) && err == nil {
			t.Fatalf("resourcePath accepted URI with NUL byte: %q -> %q", uri, path)
		}
		if err != nil {
			if isFile || path != "" {
				t.Fatalf("resourcePath returned local path %q alongside error %v", path, err)
			}
			return
		}

		parsed, parseErr := url.Parse(uri)
		if parseErr != nil || parsed.Scheme == "" {
			t.Fatalf("resourcePath accepted unparseable/schemeless URI %q", uri)
		}
		if !isFile {
			if strings.EqualFold(parsed.Scheme, "file") {
				t.Fatalf("resourcePath returned non-file without error for file URI %q", uri)
			}
			return
		}

		if !strings.EqualFold(parsed.Scheme, "file") {
			t.Fatalf("resourcePath returned local path %q for non-file URI %q", path, uri)
		}
		if !filepath.IsAbs(path) {
			t.Fatalf("resourcePath returned non-absolute path %q for %q", path, uri)
		}
		if strings.ContainsRune(path, 0) {
			t.Fatalf("resourcePath returned path containing NUL for %q", uri)
		}
		if strings.Contains(uri, "?") || strings.Contains(uri, "#") {
			t.Fatalf("resourcePath accepted file URI with query or fragment: %q", uri)
		}
		if parsed.User != nil || parsed.Opaque != "" || (parsed.Host != "" && parsed.Host != "localhost") {
			t.Fatalf("resourcePath accepted disallowed file URI authority/opaque: %q", uri)
		}
	})
}

// FuzzTranslatePromptAndResource fuzzes prompt block decoding, embedded
// resource translation, compact command detection, and fullSessionID checks.
func FuzzTranslatePromptAndResource(f *testing.F) {
	seeds := []string{
		``,
		`null`,
		`{}`,
		`[]`,
		`{"type":"text","text":"hello","_meta":{"k":"v"},"annotations":{}}`,
		`{"type":"text","text":"/compact"}`,
		`{"type":"text","text":" /compact "}`,
		`{"type":"text","text":"hi","_meta":null,"annotations":null}`,
		`{"type":"image","mimeType":"image/png","data":"AA==","uri":"file:///a.png","_meta":{}}`,
		`{"type":"image","mimeType":"image/png","data":null}`,
		`{"type":"resource_link","uri":"file:///work/a.go","name":"a.go","mimeType":"text/x-go","title":"A","description":"D","size":42,"_meta":{}}`,
		`{"type":"resource_link","uri":"https://example.com/x","name":"x","size":0}`,
		`{"type":"resource_link","uri":"file:///work/a.go","name":"a.go","size":-1}`,
		`{"type":"resource_link","uri":"file://evil/a.go","name":"a.go"}`,
		`{"type":"resource","resource":{"uri":"file:///work/a.go","text":"package a","mimeType":"text/plain","_meta":{"a":1}}}`,
		`{"type":"resource","resource":{"uri":"file:///work/a.bin","blob":"AAEC","mimeType":"application/octet-stream"}}`,
		`{"type":"resource","resource":{"uri":"file:///work/a.go","text":"a","blob":"b"}}`,
		`{"type":"resource","resource":{"uri":"file:///work/a.go","text":null}}`,
		`{"type":"resource","resource":{"uri":"file:///work/a.go"}}`,
		`{"type":"resource","resource":null}`,
		`{"type":"unknown","text":"x"}`,
		`{"type":"text","text":"hi","mimeType":"x","_meta":{"a":1},"meta":"old","mime_type":"old"}`,
		"{\"type\":\"text\",\"text\":\"\xff\xfe\"}",
	}
	for _, s := range seeds {
		f.Add([]byte(s), "0194f2a0-1234-7000-8000-000000000001")
	}
	f.Add([]byte(`{"uri":"file:///a","text":"ok","mimeType":"text/plain","_meta":{}}`), "not-a-uuid")
	f.Add([]byte(`{"uri":"file:///a","blob":"AA=="}`), "0194F2A0-1234-7000-8000-000000000001")

	f.Fuzz(func(t *testing.T, raw []byte, sessionID string) {
		if len(raw) > 64*1024 {
			return
		}

		// 1. decodeBlock + translatePrompt agreement and invariants.
		fields, blockErr := decodeBlock(raw)
		translated, promptErr := translatePrompt([]json.RawMessage{raw})
		if (blockErr == nil) != (promptErr == nil) {
			t.Fatalf("decodeBlock/translatePrompt error mismatch: block=%v prompt=%v for %q", blockErr, promptErr, raw)
		}
		if blockErr == nil {
			if len(translated) != 1 || !json.Valid(translated[0]) {
				t.Fatalf("translatePrompt produced invalid output: %q", translated)
			}
			for _, forbidden := range []string{"mimeType", "_meta"} {
				if _, exists := fields[forbidden]; exists {
					t.Fatalf("decodeBlock left ACP field %q unrenamed: %q", forbidden, translated[0])
				}
			}
			var kind string
			if err := json.Unmarshal(fields["type"], &kind); err != nil {
				t.Fatalf("translated block has non-string type: %q", translated[0])
			}
			switch kind {
			case blockText, blockImage:
			case blockResourceLink:
				var uri string
				if err := json.Unmarshal(fields["uri"], &uri); err != nil {
					t.Fatalf("resource_link missing string uri: %q", translated[0])
				}
				if _, _, err := resourcePath(uri); err != nil {
					t.Fatalf("resource_link accepted invalid uri %q: %v", uri, err)
				}
			case blockResource:
				checkTranslatedResourceObject(t, fields["resource"])
			default:
				t.Fatalf("decodeBlock accepted unsupported type %q", kind)
			}
		}

		// 2. Direct translateResource fuzzing.
		if res, err := translateResource(raw); err == nil {
			checkTranslatedResourceObject(t, res)
		}

		// 3. isCompactPrompt oracle check.
		gotCompact := isCompactPrompt([]json.RawMessage{raw})
		var obj map[string]any
		wantCompact := false
		if json.Unmarshal(raw, &obj) == nil {
			kind, okKind := obj["type"].(string)
			text, okText := obj["text"].(string)
			wantCompact = okKind && okText && kind == blockText && text == compactPrompt
		}
		if gotCompact != wantCompact {
			t.Fatalf("isCompactPrompt(%q) = %v, want %v", raw, gotCompact, wantCompact)
		}

		// 4. fullSessionID oracle check.
		if got, want := fullSessionID(sessionID), isLowerHexUUID(sessionID); got != want {
			t.Fatalf("fullSessionID(%q) = %v, want %v", sessionID, got, want)
		}
	})
}

func checkTranslatedResourceObject(t *testing.T, raw json.RawMessage) {
	t.Helper()
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil || fields == nil {
		t.Fatalf("translated resource is not a JSON object: %q", raw)
	}
	for _, forbidden := range []string{"mimeType", "_meta"} {
		if _, exists := fields[forbidden]; exists {
			t.Fatalf("translated resource left ACP field %q: %q", forbidden, raw)
		}
	}
	var uri string
	if err := json.Unmarshal(fields["uri"], &uri); err != nil || string(fields["uri"]) == "null" {
		t.Fatalf("translated resource missing string uri: %q", raw)
	}
	rawText, hasText := fields["text"]
	rawBlob, hasBlob := fields["blob"]
	if hasText == hasBlob {
		t.Fatalf("translated resource must have exactly one of text/blob: %q", raw)
	}
	payload := rawText
	if hasBlob {
		payload = rawBlob
	}
	var value string
	if err := json.Unmarshal(payload, &value); err != nil || string(payload) == "null" {
		t.Fatalf("translated resource payload is not a string: %q", raw)
	}
}

func isLowerHexUUID(id string) bool {
	if len(id) != 36 {
		return false
	}
	for i := range len(id) {
		c := id[i]
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {
				return false
			}
			continue
		}
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

// FuzzSessionResources drives session resource invalidation, title updates,
// command catalog sorting/deduplication, and plan updates across v1 and v2.
func FuzzSessionResources(f *testing.F) {
	f.Add([]byte{0, 1, 2, 3, 4, 5, 6, 7}, false, false)
	f.Add([]byte{1, 1, 2, 2, 3, 3, 4, 4}, true, true)
	f.Add([]byte{10, 20, 30, 40, 50, 60}, false, true)
	f.Add([]byte{0, 8, 16, 24, 32, 40, 48}, true, false)

	f.Fuzz(func(t *testing.T, ops []byte, v2, planUpdates bool) {
		if len(ops) > 128 {
			ops = ops[:128]
		}
		w := newWriter(io.Discard)
		a := &adapter{writer: w, cancel: func() {}}
		s := &session{
			id:          "sess-1",
			io:          &a.sessionIO,
			v2:          v2,
			planUpdates: planUpdates,
		}

		urls := []string{
			"/sessions/sess-1",
			"/sessions/sess-1/catalog",
			"/sessions/sess-1/acp-plan",
			"/sessions/other",
			"/sessions/sess-1/settings",
			"",
		}
		titles := []string{"", "Title A", "Title B", "Title \u00fc"}

		for _, b := range ops {
			switch b % 4 {
			case 0:
				u := urls[int(b/4)%len(urls)]
				kinds := []string{"session", "catalog", "extension", "settings"}
				ev := daemon.ResourceInvalidation{Kind: kinds[int(b/32)%len(kinds)], URL: u}
				before := s.resources.pending
				s.invalidateResources(ev)
				want := before
				switch {
				case ev.Kind == "session" && ev.URL == "/sessions/sess-1":
					want |= titleResource
				case ev.Kind == "catalog" && ev.URL == "/sessions/sess-1/catalog":
					want |= commandsResource
				case ev.Kind == "extension" && ev.URL == "/sessions/sess-1/acp-plan":
					want |= planResource
				}
				if s.resources.pending != want {
					t.Fatalf("invalidateResources(%+v): pending=%d, want %d", ev, s.resources.pending, want)
				}
			case 1:
				title := titles[int(b/4)%len(titles)]
				hadSent := s.resources.sent&titleResource != 0
				same := hadSent && s.resources.title == title
				beforeQ := len(w.queue)
				s.publishTitle(title)
				if same && len(w.queue) != beforeQ {
					t.Fatalf("publishTitle emitted duplicate update for %q", title)
				}
				if !same && len(w.queue) != beforeQ+1 {
					t.Fatalf("publishTitle failed to emit update for %q", title)
				}
			case 2:
				n := int(b/4) % 6
				skills := make([]daemon.SessionCommand, 0, n)
				names := []string{"/zeta", "alpha", "/beta", "//slash", "compact", ""}
				for i := range n {
					skillName := "skill"
					if (int(b)+i)%3 == 0 {
						skillName = ""
					}
					skills = append(skills, daemon.SessionCommand{
						Name:        names[(int(b)+i)%len(names)],
						Description: "desc",
						SkillName:   skillName,
					})
				}
				s.advertiseCommands(skills)
				if len(s.resources.commands) < localCommands || s.resources.commands[0].Name != compactCommand || s.resources.commands[1].Name != mcpSignInCommand || s.resources.commands[2].Name != mcpSignOutCommand {
					t.Fatalf("advertiseCommands lost the leading local commands: %+v", s.resources.commands)
				}
				if !slices.IsSortedFunc(s.resources.commands[localCommands:], func(a, b sdk.AvailableCommand) int {
					return strings.Compare(a.Name, b.Name)
				}) {
					t.Fatalf("advertiseCommands did not sort skills: %+v", s.resources.commands)
				}
				beforeRepeat := len(w.queue)
				s.advertiseCommands(skills)
				if len(w.queue) != beforeRepeat {
					t.Fatalf("advertiseCommands emitted duplicate update on identical input")
				}
			case 3:
				n := int(b/4) % 5
				plan := protocol.ACPPlan{}
				for i := range n {
					plan.Items = append(plan.Items, struct {
						CreatedAt string `json:"created_at"`
						Done      bool   `json:"done"`
						ID        int64  `json:"id"`
						Text      string `json:"text"`
					}{
						ID:   int64(i + 1),
						Text: "step",
						Done: (int(b)+i)%2 == 0,
					})
				}
				s.publishPlan(plan)
				if len(s.resources.plan) != n {
					t.Fatalf("publishPlan stored %d entries, want %d", len(s.resources.plan), n)
				}
				beforeRepeat := len(w.queue)
				s.publishPlan(plan)
				if len(w.queue) != beforeRepeat {
					t.Fatalf("publishPlan emitted duplicate update on identical input")
				}
			}
		}

		// Every queued JSON-RPC notification must be valid JSON.
		for i, msg := range w.queue {
			if !json.Valid(msg.data) {
				t.Fatalf("queued notification %d is invalid JSON: %q", i, msg.data)
			}
		}
	})
}
