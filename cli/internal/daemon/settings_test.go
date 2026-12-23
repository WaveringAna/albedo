// Settings and extension tests check optional fields, saved values and request
// shapes against controlled endpoints, including provider and service failures.
package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"pgregory.net/rapid"
)

// serveSettings answers GET /settings with two http servers, plain (no OAuth)
// and hosted, whose saved ceiling is `ceiling` (nil when they name none).
func serveSettings(t *testing.T, w http.ResponseWriter, ceiling any) {
	t.Helper()
	w.Header().Set("Content-Type", "application/json")
	groups := map[string]any{}
	for _, name := range []string{"providers", "mcp", "extensions", "extension_settings", "capabilities", "models", "ui"} {
		groups[name] = map[string]any{"url": "/settings/" + name, "etag": `"` + name + `-1"`}
	}
	def := func(url string, oauth bool) map[string]any {
		return map[string]any{
			"enabled":              true,
			"transport":            "http",
			"socket":               nil,
			"channel":              false,
			"command":              nil,
			"arguments":            []string{},
			"cwd":                  nil,
			"url":                  url,
			"environment":          map[string]any{},
			"headers":              map[string]any{},
			"bearer_token_env_var": nil,
			"oauth":                oauth,
			"enabled_tools":        nil,
			"disabled_tools":       []string{},
			"startup_timeout_ms":   20000,
			"call_timeout_ms":      60000,
			"max_call_timeout_ms":  ceiling,
			"protocol_version":     nil,
			"secret_presence":      map[string]any{"bearer_token": false, "environment": []string{}, "headers": []string{}},
			"auth":                 map[string]any{"state": "none", "account": nil, "expires_at": nil, "scope": nil, "step_up": nil, "reason": nil, "client": nil, "client_issuer": nil},
		}
	}
	hosted := def("https://hosted.example/mcp", true)
	hosted["auth"].(map[string]any)["client_issuer"] = "https://auth.example"
	err := json.NewEncoder(w).Encode(map[string]any{
		"providers":          map[string]any{"default_profile": nil, "profiles": map[string]any{}},
		"mcp":                map[string]any{"definitions": map[string]any{"plain": def("https://plain.example/mcp", false), "hosted": hosted}},
		"extensions":         map[string]any{"defaults": map[string]bool{}},
		"extension_settings": map[string]any{"sections": []any{}},
		"capabilities":       map[string]any{"preferences": map[string]bool{}},
		"models":             map[string]any{"raised_caps": map[string]bool{}, "compact_at": map[string]int{}},
		"ui":                 map[string]any{"thinking": false, "tools": false, "dismissed_notices": []string{}, "web_allow": []string{}},
		"group_resources":    groups,
	})
	if err != nil {
		t.Error(err)
	}
}

func TestGetSettingsPropagatesMCPOAuth(t *testing.T) {
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		serveSettings(t, w, nil)
	})

	settings, err := GetSettings(t.Context(), conn)
	if err != nil {
		t.Fatal(err)
	}
	if settings.MCP["plain"].OAuth == nil || *settings.MCP["plain"].OAuth {
		t.Fatalf("expected plain.OAuth=false, got %v", settings.MCP["plain"].OAuth)
	}
	if settings.MCP["hosted"].OAuth == nil || !*settings.MCP["hosted"].OAuth {
		t.Fatalf("expected hosted.OAuth=true, got %v", settings.MCP["hosted"].OAuth)
	}
	if got := settings.Credentials.MCP["hosted"].Auth.ClientIssuer; got != "https://auth.example" {
		t.Fatalf("expected hosted client issuer, got %q", got)
	}
}

// A server saved without a ceiling, read and saved again with an unrelated
// change, sends none, so its saved definition and fingerprint stay as they
// were; a ceiling the server set goes back as it was.
func TestSaveMCPSendsOnlyACeilingTheServerSet(t *testing.T) {
	for _, ceiling := range []any{nil, 600000} {
		var sent map[string]any
		conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodPatch {
				_ = json.NewDecoder(r.Body).Decode(&sent)
				w.Header().Set("Content-Type", "application/problem+json")
				w.WriteHeader(http.StatusServiceUnavailable)
				_ = json.NewEncoder(w).Encode(map[string]any{"type": "about:blank", "title": "Recorded", "status": 503, "detail": "the test keeps the patch", "code": "settings_unavailable"})
				return
			}
			serveSettings(t, w, ceiling)
		})
		settings, err := GetSettings(t.Context(), conn)
		if err != nil {
			t.Fatal(err)
		}
		server := settings.MCP["plain"]
		server.Channel = true
		_, _ = SaveMCP(t.Context(), conn, "", MCPUpdateRequest{Name: "plain", ETag: `"mcp-1"`, Server: &server})
		definitions, _ := sent["definitions"].(map[string]any)
		definition, _ := definitions["plain"].(map[string]any)
		if definition == nil {
			t.Fatalf("no definition patch was sent: %v", sent)
		}
		got, present := definition["max_call_timeout_ms"]
		switch {
		case ceiling == nil && present:
			t.Fatalf("a server without a ceiling was sent %v", got)
		case ceiling != nil && got != float64(600000):
			t.Fatalf("a set ceiling went back as %v", got)
		}
	}
}

// A server that fails its connection check is refused with what the daemon
// said, and as an answer it is sure of: nothing was saved, so the save is not
// reported as one that may have gone through.
func TestSaveMCPReportsAFailedCheckAsARefusal(t *testing.T) {
	detail := "MCP server 'docs' failed its connection check, so nothing was saved: the MCP server exited with status 1"
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		testwire.WriteProblem(w, http.StatusUnprocessableEntity, protocol.ProblemMcpServerUnreachable, detail)
	})
	server := config.MCPServer{Type: "stdio", Command: "docs-server"}
	_, err := SaveMCP(t.Context(), conn, "", MCPUpdateRequest{Name: "docs", ETag: `"mcp-1"`, Server: &server})
	if _, uncertain := errors.AsType[*UncertainOutcomeError](err); uncertain {
		t.Fatalf("a refused check was reported as uncertain: %v", err)
	}
	refusal, ok := errors.AsType[*APIError](err)
	if !ok || refusal.Code != protocol.ProblemMcpServerUnreachable || err.Error() != detail {
		t.Fatalf("SaveMCP returned %#v", err)
	}
}

// Bedrock API mode must survive the typed settings adapter and conditional
// edits. A loopback test peer, not a provider or daemon, owns these fixtures.

func TestBedrockAPISettingsRoundTrip(t *testing.T) {
	for _, api := range []any{nil, "messages", "converse"} {
		t.Run(stringOrDefault(api), func(t *testing.T) {
			profile := map[string]any{
				"extension": "bedrock", "api": api, "endpoint": nil,
				"protocol": "chat_completions", "model": "amazon.nova-pro-v1:0", "effort": nil,
				"image_edge": nil, "account_id": nil, "account_ids": []string{"first", "second"}, "project": nil, "location": nil, "has_key": true, "rotation": "spread",
			}
			conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				if r.Method == http.MethodGet && r.URL.Path == "/settings" {
					groups := map[string]any{}
					for _, name := range []string{"providers", "mcp", "extensions", "extension_settings", "capabilities", "models", "ui"} {
						groups[name] = map[string]any{"url": "/settings/" + name, "etag": `"` + name + `-1"`}
					}
					_ = json.NewEncoder(w).Encode(map[string]any{
						"providers":          map[string]any{"default_profile": "aws", "profiles": map[string]any{"aws": profile}},
						"mcp":                map[string]any{"definitions": map[string]any{}},
						"extensions":         map[string]any{"defaults": map[string]bool{}},
						"extension_settings": map[string]any{"sections": []any{}},
						"capabilities":       map[string]any{"preferences": map[string]bool{}},
						"models":             map[string]any{"raised_caps": map[string]bool{}, "compact_at": map[string]int{}},
						"ui":                 map[string]any{"thinking": false, "tools": false, "dismissed_notices": []string{}, "web_allow": []string{}},
						"group_resources":    groups,
					})
					return
				}
				if r.Method != http.MethodPatch || r.URL.String() != "/settings/providers" || r.Header.Get("If-Match") != `"providers-1"` {
					t.Errorf("wrong provider save: %s %s %v", r.Method, r.URL, r.Header)
				}
				var body map[string]any
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
					t.Error(err)
				}
				sent := body["profiles"].(map[string]any)["aws"].(map[string]any)
				if api == nil {
					if _, present := sent["api"]; present {
						t.Errorf("default API must stay omitted: %v", sent)
					}
				} else if sent["api"] != api {
					t.Errorf("save changed API: %v", sent)
				}
				ids, ok := sent["account_ids"].([]any)
				if !ok || len(ids) != 2 || ids[0] != "first" || ids[1] != "second" || sent["account_id"] != nil || sent["rotation"] != "spread" {
					t.Errorf("save changed explicit rotation: %v", sent)
				}
				if sent["protocol"] != "chat_completions" || sent["extension"] != "bedrock" {
					t.Errorf("save changed replay: %v", sent)
				}
				testwire.WriteProblem(w, http.StatusConflict, "profile_exists", "fixture refusal")
			})
			got, err := ProviderProfiles(t.Context(), conn)
			if err != nil {
				t.Fatal(err)
			}
			settings := got.Providers["aws"]
			wantAPI, _ := api.(string)
			if settings.AccountID != nil || len(settings.AccountIDs) != 2 || settings.AccountIDs[0] != "first" || settings.AccountIDs[1] != "second" || settings.API != wantAPI || settings.Protocol != "chat_completions" || !settings.HasKey || got.ETag != `"providers-1"` {
				t.Fatalf("GET lost profile settings: %+v", got)
			}
			validated, err := settings.Validate()
			if err != nil {
				t.Fatal(err)
			}
			if err := SaveProvider(t.Context(), conn, "aws", validated, got.ETag); err == nil {
				t.Fatal("fixture refused save, adapter accepted it")
			}
		})
	}
}

func stringOrDefault(api any) string {
	if value, ok := api.(string); ok {
		return value
	}
	return "default"
}

func TestBedrockAPISaveRequiresObservedValidatorAndDoesNotRetryConflict(t *testing.T) {
	var calls atomic.Int32
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		profile := body["profiles"].(map[string]any)["aws"].(map[string]any)
		if profile["api"] != "converse" || r.Header.Get("If-Match") != `"observed"` {
			t.Errorf("lost conditional API patch: %v %v", body, r.Header)
		}
		w.WriteHeader(http.StatusPreconditionFailed)
		_, _ = io.WriteString(w, `{"type":"about:blank","title":"Changed","status":412,"code":"precondition_failed","detail":"fixture stale validator"}`)
	})
	settings := config.Settings{Extension: "bedrock", API: "converse", Model: "fixture", Protocol: "chat_completions"}
	if err := SaveProvider(t.Context(), conn, "aws", settings, ""); err == nil || calls.Load() != 0 {
		t.Fatal("unobserved patch reached peer")
	}
	if err := SaveProvider(t.Context(), conn, "aws", settings, `"observed"`); err == nil || calls.Load() != 1 {
		t.Fatalf("conditional patch retried: %v, %d calls", err, calls.Load())
	}
}

func TestDeclaredBooleanSettingKeepsFalseDistinctFromUnset(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		state := rapid.IntRange(0, 2).Draw(rt, "nullable Boolean")
		raw := "null"
		switch state {
		case 1:
			raw = "false"
		case 2:
			raw = "true"
		}
		got, err := declaredValue(SettingBoolean, json.RawMessage(raw))
		if err != nil {
			rt.Fatal(err)
		}
		if got.Set() != (state != 0) || (got.Boolean != nil) != (state != 0) {
			rt.Fatalf("lost presence for %s", raw)
		}
		if state != 0 && *got.Boolean != (state == 2) {
			rt.Fatalf("wrong Boolean for %s", raw)
		}
	})
}

func TestDeclaredBooleanSettingRejectsNonBooleanValues(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		raw := rapid.SampledFrom([]string{`0`, `1`, `"true"`, `"false"`, `{}`, `[]`}).Draw(rt, "invalid Boolean")
		if _, err := declaredValue(SettingBoolean, json.RawMessage(raw)); err == nil {
			rt.Fatalf("accepted %s", raw)
		}
	})
}

func TestSetModelCapsPreservesExplicitNullCompactWindow(t *testing.T) {
	cases := []struct {
		name      string
		compactAt int
		wantJSON  string
	}{
		{name: "zero clears window with explicit null", compactAt: 0, wantJSON: `null`},
		{name: "positive sets window", compactAt: 64000, wantJSON: `64000`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var body []byte
			conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodPatch || r.URL.Path != "/settings/models" {
					t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
					w.WriteHeader(http.StatusNotFound)
					return
				}
				var err error
				body, err = io.ReadAll(r.Body)
				if err != nil {
					t.Error(err)
				}
				w.Header().Set("Content-Type", "application/json")
				models := map[string]any{"raised_caps": map[string]bool{}, "compact_at": map[string]int{}}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"group":       "models",
					"application": map[string]any{"composition_changed": false, "validation": "not_applicable", "warnings": []any{}},
					"resource":    map[string]any{"url": "/settings/models", "etag": `"models-2"`, "value": models},
				})
			})

			compactAt := tc.compactAt
			etag, err := SetModelCaps(t.Context(), conn, ModelCapsRequest{
				Model:     "claude-opus",
				ETag:      `"models-1"`,
				CompactAt: &compactAt,
			})
			if err != nil {
				t.Fatal(err)
			}
			if etag != `"models-2"` {
				t.Fatalf("etag = %q, want %q", etag, `"models-2"`)
			}

			var sent struct {
				CompactAt map[string]json.RawMessage `json:"compact_at"`
			}
			if err := json.Unmarshal(body, &sent); err != nil {
				t.Fatalf("unmarshal patch %s: %v", body, err)
			}
			raw, ok := sent.CompactAt["claude-opus"]
			if !ok {
				t.Fatalf("compact_at missing model key in %s", body)
			}
			if string(raw) != tc.wantJSON {
				t.Fatalf("compact_at[claude-opus] = %s, want %s (full body: %s)", raw, tc.wantJSON, body)
			}
		})
	}
}

// SaveMCP turns a typed secret patch and a server's tool allowlist into the
// settings merge patch. An omitted field must keep what is saved, a nil entry
// must remove only its name, a clear must name every stored entry, a server
// with no allowlist must send null, because an empty list allows no tool at
// all, and a server without a protocol version pin must not send one, so a pin
// saved elsewhere is kept.

// mcpSecretChoice is what one generated patch does to one secret field.
type mcpSecretChoice int

const (
	mcpSecretKeep mcpSecretChoice = iota
	mcpSecretEdit
	mcpSecretClear
)

func drawMCPSecretMap(rt *rapid.T, label string) (map[string]*string, mcpSecretChoice) {
	choice := mcpSecretChoice(rapid.IntRange(0, 2).Draw(rt, label+" choice"))
	if choice != mcpSecretEdit {
		return nil, choice
	}
	entries := map[string]*string{}
	for _, name := range rapid.SliceOfDistinct(rapid.SampledFrom([]string{"A", "B", "C"}), rapid.ID[string]).Draw(rt, label+" names") {
		if rapid.Bool().Draw(rt, label+" "+name+" removed") {
			entries[name] = nil
		} else {
			entries[name] = new(rapid.SampledFrom([]string{"one", "two"}).Draw(rt, label+" "+name+" value"))
		}
	}
	return entries, choice
}

func TestSaveMCPSendsTheSecretAndAllowlistPatch(t *testing.T) {
	var mu sync.Mutex
	var body map[string]any
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPatch || r.URL.Path != "/settings/mcp" {
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			http.NotFound(w, r)
			return
		}
		raw, _ := io.ReadAll(r.Body)
		mu.Lock()
		body = nil
		_ = json.Unmarshal(raw, &body)
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(testwire.SettingsChange("mcp", map[string]any{"definitions": map[string]any{}}))
	})
	property.Check(t, func(rt *rapid.T) {
		stored := MCPSecretNames{
			Headers: rapid.SliceOfDistinct(rapid.SampledFrom([]string{"A", "B", "C"}), rapid.ID[string]).Draw(rt, "stored headers"),
			Env:     rapid.SliceOfDistinct(rapid.SampledFrom([]string{"A", "B", "C"}), rapid.ID[string]).Draw(rt, "stored env"),
		}
		var patch MCPSecretsPatch
		token := rapid.IntRange(0, 2).Draw(rt, "bearer token")
		switch token {
		case 1:
			patch.BearerToken = new("token")
		case 2:
			patch.RemoveBearerToken = true
		}
		var headers, env mcpSecretChoice
		patch.Headers, headers = drawMCPSecretMap(rt, "headers")
		patch.ClearHeaders = headers == mcpSecretClear
		patch.Env, env = drawMCPSecretMap(rt, "env")
		patch.ClearEnv = env == mcpSecretClear
		tools := rapid.SampledFrom([][]string{nil, {}, {"echo"}, {"echo", "read"}}).Draw(rt, "enabled tools")
		pin := rapid.SampledFrom([]string{"", "2025-03-26", "2024-11-05"}).Draw(rt, "protocol version")
		server := config.MCPServer{Type: "http", URL: "http://127.0.0.1:1/mcp", Enabled: new(false), EnabledTools: tools, ProtocolVersion: pin}

		if _, err := SaveMCP(t.Context(), conn, "s", MCPUpdateRequest{Name: "server", ETag: `"mcp-a"`, Server: &server, Secrets: patch, StoredSecrets: stored}); err != nil {
			rt.Fatal(err)
		}
		mu.Lock()
		sent := body
		mu.Unlock()
		definition, _ := sent["definitions"].(map[string]any)["server"].(map[string]any)
		if definition == nil {
			rt.Fatalf("patch names no server: %v", sent)
		}
		if enabled, present := definition["enabled_tools"]; !present || (len(tools) == 0) != (enabled == nil) {
			rt.Fatalf("allowlist %v sent as %v (present %v)", tools, enabled, present)
		}
		if len(tools) > 0 && !slices.Equal(toStrings(definition["enabled_tools"]), tools) {
			rt.Fatalf("allowlist %v sent as %v", tools, definition["enabled_tools"])
		}
		secrets, _ := definition["secrets"].(map[string]any)
		bearer, present := secrets["bearer_token"]
		switch {
		case token == 0 && present, token == 1 && bearer != "token", token == 2 && (!present || bearer != nil):
			rt.Fatalf("bearer choice %d sent as %v (present %v)", token, bearer, present)
		}
		checkMCPSecretMap(rt, "headers", secrets, "headers", patch.Headers, headers, stored.Headers)
		checkMCPSecretMap(rt, "environment", secrets, "environment", patch.Env, env, stored.Env)
		checkMCPPin(rt, definition, pin)
	})
}

func checkMCPPin(rt *rapid.T, definition map[string]any, pin string) {
	sent, present := definition["protocol_version"]
	if present != (pin != "") || (present && sent != pin) {
		rt.Fatalf("protocol version %q sent as %v (present %v)", pin, sent, present)
	}
}

func checkMCPSecretMap(rt *rapid.T, label string, secrets map[string]any, key string, edit map[string]*string, choice mcpSecretChoice, stored []string) {
	got, present := secrets[key]
	if choice == mcpSecretKeep {
		if present {
			rt.Fatalf("kept %s sent %v", label, got)
		}
		return
	}
	want := map[string]any{}
	if choice == mcpSecretClear {
		for _, name := range stored {
			want[name] = nil
		}
	} else {
		for name, value := range edit {
			if value == nil {
				want[name] = nil
			} else {
				want[name] = *value
			}
		}
	}
	sent, _ := got.(map[string]any)
	if !present || sent == nil || !maps.Equal(sent, want) {
		rt.Fatalf("%s choice %d sent %v, want %v", label, choice, got, want)
	}
}

func toStrings(value any) []string {
	items, _ := value.([]any)
	result := []string{}
	for _, item := range items {
		text, _ := item.(string)
		result = append(result, text)
	}
	return result
}

// Authentication recovery must retry the captured flow and secret fields.
// A controlled peer changes discovery between attempts to expose rebinding.

func TestLoginRetryFreezesAdvertisedFlowAndSecretFields(t *testing.T) {
	values := map[string]json.RawMessage{"tenant": json.RawMessage(`"original"`), "secret": json.RawMessage(`"one-time-secret"`)}
	var admitted []string
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/auth/logins/chosen-login" {
			t.Errorf("changed login identity: %s", r.URL)
		}
		if r.Method == http.MethodGet {
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{"type":"about:blank","title":"Not found","status":404,"code":"not_found","detail":"No retained login"}`)
			return
		}
		if r.Method != http.MethodPut {
			t.Errorf("wrong login admission method %s", r.Method)
		}
		body, _ := io.ReadAll(r.Body)
		admitted = append(admitted, string(body))
		if len(admitted) == 1 {
			values["secret"] = json.RawMessage(`"edited-after-send"`)
			delete(values, "tenant")
			w.WriteHeader(http.StatusCreated)
			_, _ = io.WriteString(w, `{"invalid":"acknowledgment"}`)
			return
		}
		w.Header().Set("ETag", `"login-a"`)
		_ = json.NewEncoder(w).Encode(map[string]any{"id": "chosen-login", "provider": "provider", "url": "https://provider.example/authorize", "expires_at": "2026-10-04T00:00:00Z", "state": "waiting", "instructions": nil, "progress": "Waiting", "accounts": []any{}, "failure": nil})
	})
	result, err := StartSignInWithID(t.Context(), conn, "chosen-login", "provider", "device", values)
	if err != nil || result.ETag != `"login-a"` || len(admitted) != 2 || admitted[0] != admitted[1] {
		t.Fatalf("login intent changed across retry: %v %#v %v", err, result, admitted)
	}
	var request map[string]any
	_ = json.Unmarshal([]byte(admitted[0]), &request)
	if request["flow"] != "device" || request["values"].(map[string]any)["secret"] != "one-time-secret" {
		t.Fatalf("advertised flow or secret omitted: %v", request)
	}
}

// The daemon cannot manufacture an invalid extension schema or result. This
// controlled peer verifies the effect is never replayed and omitted form values
// do not become unintended null writes.

// Changing a session's model also makes it what new sessions start on. The
// profile's reasoning changes only when the person asks to save it, because
// other sessions follow it.

type changeModelRequest struct {
	path string
	body map[string]any
}

func TestChangeModelSavesTheDefaultAndReasoningOnlyWhenAsked(t *testing.T) {
	var mu sync.Mutex
	var seen []changeModelRequest
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var body map[string]any
		_ = json.Unmarshal(raw, &body)
		mu.Lock()
		seen = append(seen, changeModelRequest{path: r.URL.Path, body: body})
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPatch && r.URL.Path == "/sessions/s/configuration":
			resource := testwire.Configuration("s")
			value := maps.Clone(resource["value"].(map[string]any))
			maps.Copy(value, map[string]any{"provider_profile": body["provider_profile"], "model": body["model"], "effort": body["effort"]})
			resource["value"], resource["etag"] = value, `"saved"`
			_ = json.NewEncoder(w).Encode(map[string]any{"resource": resource, "application": map[string]any{"desired_revision": "desired", "loaded_revision": nil, "needs_reload": false}})
		case r.Method == http.MethodPatch && r.URL.Path == "/settings/providers":
			_ = json.NewEncoder(w).Encode(testwire.SettingsChange("providers", map[string]any{"default_profile": body["default_profile"], "profiles": map[string]any{}}))
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			http.NotFound(w, r)
		}
	})
	property.Check(t, func(rt *rapid.T) {
		provider := rapid.SampledFrom([]string{"work", "home"}).Draw(rt, "provider")
		model := rapid.SampledFrom([]string{"o3", "o3-mini"}).Draw(rt, "model")
		effort := rapid.SampledFrom([]string{"low", "high", "inherit"}).Draw(rt, "effort")
		saveEffort := rapid.Bool().Draw(rt, "save effort")
		mu.Lock()
		seen = nil
		mu.Unlock()
		selection, err := ChangeModel(t.Context(), conn, "s", ModelChangeRequest{Model: model, Provider: provider, Effort: effort, ETag: `"seen"`, DefaultETag: `"providers-a"`, SaveEffort: saveEffort})
		if err != nil {
			rt.Fatal(err)
		}
		if selection.Profiles == nil || selection.Profiles.Active != provider || selection.Profiles.ETag == "" {
			rt.Fatalf("saved profiles %+v do not start on %s", selection.Profiles, provider)
		}
		mu.Lock()
		requests := slices.Clone(seen)
		mu.Unlock()
		saves := slices.DeleteFunc(slices.Clone(requests), func(r changeModelRequest) bool { return r.path != "/settings/providers" })
		if len(saves) != 1 {
			rt.Fatalf("saving defaults sent %d provider patches", len(saves))
		}
		patch := saves[0].body
		if patch["default_profile"] != provider || len(patch) != 2 {
			rt.Fatalf("patch %v does not only start new sessions on %s", patch, provider)
		}
		profiles, _ := patch["profiles"].(map[string]any)
		profile, _ := profiles[provider].(map[string]any)
		if len(profiles) != 1 || profile == nil || profile["model"] != model {
			rt.Fatalf("profile patch %v does not save %s on %s alone", profiles, model, provider)
		}
		if got, ok := profile["effort"]; ok != (saveEffort && effort != "inherit") || ok && got != effort {
			rt.Fatalf("effort %s with save %v saved as %v (present %v)", effort, saveEffort, got, ok)
		}
	})
}

// Loaded commands and pages must remain usable when later discovery fails.
// A controlled peer fails catalog reads while keeping declared routes available.

func TestLoadedCommandsRemainReadableWhenDiscoveryFails(t *testing.T) {
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/sessions/s/catalog" {
			t.Errorf("unexpected catalog request: %s %s", r.Method, r.URL)
		}
		name := "/retained"
		var next *string
		if r.URL.Query().Get("next") == "" {
			next = new("loaded-page")
		} else {
			if r.URL.Query().Get("next") != "loaded-page" {
				t.Errorf("unexpected loaded continuation: %s", r.URL)
			}
			name = "/second"
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"discovery":         nil,
			"discovery_failure": map[string]any{"code": "discovery_unavailable", "detail": "Saved preferences cannot be read."},
			"loaded": map[string]any{"revision": "loaded-real", "next": next, "commands": []any{map[string]any{
				"id": "skills:" + name, "slash_name": name, "description": "Loaded skill", "arguments": []any{}, "caller_permissions": []string{"human"}, "delivery": "input", "command_id": name,
			}}},
		})
	})
	commands, err := ListSessionCommands(t.Context(), conn, "s")
	if err != nil || len(commands) != 2 || commands[0].CommandID != "/retained" || commands[1].CommandID != "/second" {
		t.Fatalf("loaded commands were erased by discovery failure: %+v %v", commands, err)
	}
	catalog, err := GetCapabilityCatalog(t.Context(), conn, "s")
	failure, ok := errors.AsType[*CatalogDiscoveryError](err)
	if !ok || failure.Code != "discovery_unavailable" || failure.Detail != "Saved preferences cannot be read." || catalog.Revision != "" {
		t.Fatalf("fresh discovery failure was hidden or assigned a revision: %+v %v", catalog, err)
	}
}

func TestLoadedPageUsesDeclaredReadWhenDiscoveryFails(t *testing.T) {
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/sessions/s":
			_ = json.NewEncoder(w).Encode(canonicalSession("s", generationA, 0))
		case "/sessions/s/catalog":
			_, _ = w.Write([]byte(`{"discovery":null,"discovery_failure":{"code":"discovery_unavailable","detail":"unavailable"},"loaded":{"revision":"loaded","next":null,"commands":[{"id":"links","slash_name":"/link","description":"Links","arguments":[],"caller_permissions":["client"],"delivery":"read","operation":{"operation_id":"readCustomPage","method":"GET","path_template":"/extensions/custom/page","path":{},"headers":{},"body":{},"result_schema":{},"query":{"scope":{"source":"literal","value":"loaded"}}}}]}}`))
		case "/extensions/custom/page":
			if r.URL.Query().Get("scope") != "loaded" {
				t.Errorf("declared filter lost: %s", r.URL)
			}
			_, _ = w.Write([]byte(`{"page":{"title":"Retained page","empty_state":"Empty","rows":[],"glance":null,"actions":[],"summary":""}}`))
		default:
			t.Errorf("page guessed a route: %s", r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	page, err := LoadPage(t.Context(), conn, "s", "/links")
	if err != nil || page.Title != "Retained page" {
		t.Fatalf("retained aliased page unavailable: %#v, %v", page, err)
	}
}

func TestColdCommandsReportDiscoveryFailure(t *testing.T) {
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"discovery":null,"discovery_failure":{"code":"discovery_unavailable","detail":"unavailable"},"loaded":{"revision":null,"next":null,"commands":[]}}`))
	})
	_, err := ListSessionCommands(t.Context(), conn, "s")
	if _, ok := errors.AsType[*CatalogDiscoveryError](err); !ok {
		t.Fatalf("want discovery error, got %v", err)
	}
}

// The service rotation mapping every client shares: one ordered list and
// mode per service, read from a lead profile and written to every profile
// of the extension that is not pinned.

func TestServiceRotationReadsTheLeadProfile(t *testing.T) {
	accounts := []string{"a", "b", "c"}
	cases := []struct {
		profiles config.Profiles
		name     string
		mode     string
		order    []string
	}{
		{
			name: "no profile keeps auth order", profiles: config.Profiles{Providers: map[string]config.Settings{}},
			order: []string{"a", "b", "c"}, mode: RotationFailover,
		},
		{name: "automatic lead with several accounts reads as first", profiles: config.Profiles{Providers: map[string]config.Settings{
			"claude": {Extension: "claude"},
		}}, order: []string{"a", "b", "c"}, mode: RotationFirst},
		{name: "default profile leads, gone ids are dropped, the rest follow", profiles: config.Profiles{Active: "work", Providers: map[string]config.Settings{
			"alpha": {Extension: "claude", AccountIDs: []string{"a"}, Rotation: "first"},
			"work":  {Extension: "claude", AccountIDs: []string{"c", "gone", "a"}, Rotation: "spread"},
		}}, order: []string{"c", "a", "b"}, mode: RotationSpread},
		{name: "a default of another extension does not lead", profiles: config.Profiles{Active: "gpt", Providers: map[string]config.Settings{
			"gpt":   {Extension: "codex", AccountIDs: []string{"x"}},
			"plain": {Extension: "claude"},
			"zeta":  {Extension: "claude", AccountIDs: []string{"b", "a"}},
		}}, order: []string{"b", "a", "c"}, mode: RotationFailover},
	}
	for _, c := range cases {
		order, mode := ServiceRotation("claude", c.profiles, accounts)
		if !reflect.DeepEqual(order, c.order) || mode != c.mode {
			t.Errorf("%s: got %v %s, want %v %s", c.name, order, mode, c.order, c.mode)
		}
	}
	if _, mode := ServiceRotation("claude", config.Profiles{Providers: map[string]config.Settings{"c": {Extension: "claude"}}}, []string{"a"}); mode != RotationFailover {
		t.Errorf("one automatic account reads as %s", mode)
	}
}

func TestRotationPatchSkipsPinnedAndKeyedProfiles(t *testing.T) {
	profiles := config.Profiles{Providers: map[string]config.Settings{
		"claude":  {Extension: "claude"},
		"team":    {Extension: "claude", AccountIDs: []string{"a"}},
		"pinned":  {Extension: "claude", AccountID: new("a")},
		"keyed":   {Extension: "claude", HasKey: true},
		"chatgpt": {Extension: "codex"},
	}}
	got := RotationPatch("claude", profiles, []string{"b", "a"}, RotationSpread)
	wire, err := json.Marshal(got)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"profiles":{"claude":{"account_id":null,"account_ids":["b","a"],"rotation":"spread"},"team":{"account_id":null,"account_ids":["b","a"],"rotation":"spread"}}}`
	if string(wire) != want {
		t.Fatalf("patch %s, want %s", wire, want)
	}

	if RotationPatch("gemini", profiles, []string{"a"}, RotationFailover) != nil {
		t.Fatal("a service no profile runs got a patch")
	}
}

// shortcutVerbs is the documented grammar of each page's slash shortcuts:
// the action a verb runs, the form field its trailing text fills, whether it
// names an item, and whether that text may be left out.
var shortcutVerbs = map[string]map[string]struct {
	action, field  string
	item, optional bool
}{
	"/work": {
		"add":    {action: "create", field: "title"},
		"edit":   {action: "edit", field: "title", item: true},
		"status": {action: "edit", field: "status", item: true},
		"remove": {action: "delete", item: true},
	},
	"/paperclips": {
		"acknowledge": {action: "acknowledge", item: true},
		"dismiss":     {action: "dismiss", item: true},
		"reply":       {action: "reply", field: "reply", item: true},
		"resolve":     {action: "resolve", field: "resolution", item: true, optional: true},
		"remove":      {action: "delete", item: true},
	},
}

func TestPageShortcutKeepsItsItemAndMultiwordText(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		command := rapid.SampledFrom([]string{"/work", "/paperclips"}).Draw(t, "command")
		verbs := shortcutVerbs[command]
		names := make([]string, 0, len(verbs))
		for name := range verbs {
			names = append(names, name)
		}
		verb := rapid.SampledFrom(names).Draw(t, "verb")
		grammar := verbs[verb]
		space := rapid.StringMatching(` {1,3}`)
		parts := []string{verb}
		id := rapid.Int64Range(1, 1<<40).Draw(t, "id")
		if grammar.item {
			parts = append(parts, strconv.FormatInt(id, 10))
		}
		text := ""
		if grammar.field != "" && (!grammar.optional || rapid.Bool().Draw(t, "with text")) {
			text = strings.Join(rapid.SliceOfN(rapid.StringMatching(`[a-zé]{1,6}`), 1, 4).Draw(t, "words"), " ")
			parts = append(parts, text)
		}
		var lineBuilder strings.Builder
		lineBuilder.WriteString(space.Draw(t, "leading"))
		for _, part := range parts {
			lineBuilder.WriteString(part)
			lineBuilder.WriteString(space.Draw(t, "gap"))
		}
		line := lineBuilder.String()
		got, err := parsePageShortcut(command, line)
		if err != nil {
			t.Fatalf("refused %s %q: %v", command, line, err)
		}
		wantID := ""
		if grammar.item {
			wantID = strconv.FormatInt(id, 10)
		}
		if got.action != grammar.action || got.field != grammar.field || got.id != wantID || got.text != text {
			t.Fatalf("%s %q parsed as %+v", command, line, got)
		}
	})
}

// Named refusals: each breaks one rule of the grammar.
func TestPageShortcutRefusesMalformedArguments(t *testing.T) {
	for _, scenario := range []struct{ command, arguments string }{
		{"/work", "add"},
		{"/work", "edit"},
		{"/work", "edit 0 title"},
		{"/work", "edit invalid title"},
		{"/work", "status 7"},
		{"/work", "remove 7 extra"},
		{"/work", "unknown 7"},
		{"/paperclips", "reply 7"},
		{"/paperclips", "acknowledge"},
		{"/paperclips", "dismiss 7 extra"},
		{"/paperclips", "remove -1"},
		{"/paperclips", "add title"},
	} {
		if parsed, err := parsePageShortcut(scenario.command, scenario.arguments); err == nil {
			t.Errorf("accepted %s %s as %+v", scenario.command, scenario.arguments, parsed)
		}
	}
}

// A shortcut may name an item beyond the loaded page. Its row is read by ID
// in the session's workspace and keeps the validator it was read at, so a
// later edit cannot overwrite a newer one.
func TestShortcutTargetIsReadInTheSessionWorkspaceWithItsValidator(t *testing.T) {
	for _, served := range []string{"77", "78"} {
		conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet || r.URL.Path != "/extensions/work/items/77" || r.URL.Query().Get("workspace") != "/work" {
				t.Errorf("unexpected request %s %s", r.Method, r.URL)
				w.WriteHeader(http.StatusNotFound)
				return
			}
			w.Header().Set("ETag", `"rev-3"`)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": served, "workspace": "/work", "title": "off page", "notes": "kept", "parent_id": nil, "session_id": nil, "run_id": nil,
				"status": "blocked", "revision": "rev-3", "created_at": "2026-10-03T00:00:00Z", "updated_at": "2026-10-03T00:00:00Z",
			})
		})
		row, err := shortcutRow(t.Context(), conn, &Session{ID: "s", Workspace: "/work"}, "/work", "77")
		if served != "77" {
			if err == nil {
				t.Fatalf("accepted item %s for target 77: %+v", served, row)
			}
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		resource := row.wire.Resource
		if row.ID != "77" || row.Text != "off page" || row.Badge != "blocked" || resource == nil || resource.ETag != `"rev-3"` {
			t.Fatalf("captured row %+v resource %+v", row, resource)
		}
	}
}

// Dynamic choices and tool arguments must preserve integers beyond float precision.
// A controlled peer advertises exact numeric values across these client surfaces.

func TestDynamicIntegerChoicesAndToolArgumentsRemainExact(t *testing.T) {
	var field FormField
	if err := json.Unmarshal([]byte(`{"name":"version","label":"Version","type":"choice","required":true,"default":9007199254740993,"choices":[{"label":"Lower","value":9007199254740992},{"label":"Upper","value":9007199254740993}]}`), &field); err != nil {
		t.Fatal(err)
	}
	if selected := FormChoiceDefault(field); selected != 1 {
		t.Fatalf("adjacent integer defaults collapsed into choice %d", selected)
	}
	if err := validateFormValue(field, json.RawMessage(`9007199254740994`)); err == nil {
		t.Fatal("an undeclared adjacent integer choice was accepted")
	}
	conn := controlledEventsConnection(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/sessions/test/history" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = fmt.Fprint(w, `{"items":[{"id":"1","kind":"tool","phase":null,"position":1,"created_at":null,"input_id":null,"turn_id":null,"checkpoint_id":null,"content_complete":true,"content":[{"kind":"json","field":"arguments","value":{"version":9007199254740993}},{"kind":"json","field":"result","value":"ok"}],"tool":{"name":"python","tool_call_id":"call-1","progress_call_id":"progress-1","status":"completed"}}],"older":null,"newer":null,"high_water":1}`)
			return
		}
		http.NotFound(w, r)
	}, func(_ context.Context, _ testwire.FollowCommand, stream *testwire.FollowStream) {
		stream.Initial("chat")
		stream.RawBatch(fmt.Appendf(nil, `{"generation":%q,"cursor":2,"events":[{"type":"tool","sequence":2,"data":{"entry_id":"1","position":1,"tool_call_id":"call-1","progress_call_id":"progress-1","status":"completed"}}]}`, generationA))
	})
	var version any
	if err := NewChatClient(conn, "test").Stream(t.Context(), 0, func(event StreamEvent) error {
		if event.Type == EventTool {
			version = event.ToolArgs["version"]
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if version != json.Number("9007199254740993") {
		t.Fatalf("tool argument integer changed: %#v", version)
	}
}

// The Discord adapter's wire shapes: which method, content type and body each
// change sends, and that a malformed bot is refused instead of shown. A real
// daemon only ever answers well, so a controlled peer covers the refusals.

const discordBotJSON = `{"id":"b1","session_id":"s","name":"albedo","owner_id":"80351110224678912","enabled":true,"etag":"\"discord_bot-b1-4\"","state":"online","detail":null,"user":{"id":"1100","username":"albedo-infra"},"application_id":"1100","invite_url":"https://discord.com/oauth2/authorize?client_id=1100","channels":2,"allowed":1,"requests":0}`

func TestDiscordChangesSendTheirContractShapes(t *testing.T) {
	var seen []string
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		seen = append(seen, r.Method+" "+r.URL.String()+" "+r.Header.Get("Content-Type")+" "+r.Header.Get("If-Match")+" "+string(body))
		switch {
		case r.Method == http.MethodPatch:
			_, _ = io.WriteString(w, discordBotJSON)
		case r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, "/extensions/discord/bots/b1/requests/"):
			_, _ = io.WriteString(w, `{"deleted":"70351110224678914"}`)
		case r.Method == http.MethodDelete:
			_, _ = io.WriteString(w, `{"deleted":"b1"}`)
		case strings.Contains(r.URL.Path, "/channels/"):
			_, _ = io.WriteString(w, `{"channel_id":"c1","delivery":"tool","mentions_only":true}`)
		default:
			_, _ = io.WriteString(w, `{"user_id":"70351110224678914","name":"kestrel","added_at":1,"dm":true,"instructions":true}`)
		}
	})
	enabled := false
	if bot, err := EditDiscordBot(t.Context(), conn, "b1", `"discord_bot-b1-4"`, DiscordBotPatch{Enabled: protocol.SetPatch(enabled)}); err != nil || bot.Username != "albedo-infra" || bot.Invite == "" || bot.ETag != `"discord_bot-b1-4"` {
		t.Fatalf("edit = %+v, %v", bot, err)
	}
	if err := DeleteDiscordBot(t.Context(), conn, "b1", `"discord_bot-b1-4"`); err != nil {
		t.Fatal(err)
	}
	change := DiscordChannelChange{GuildID: "g1", GuildName: "lab", ChannelID: "c1", ChannelName: "albedos", Delivery: "tool", MentionsOnly: true}
	if channel, err := SetDiscordChannel(t.Context(), conn, "b1", change); err != nil || channel.Delivery != "tool" || !channel.MentionsOnly {
		t.Fatalf("set channel = %+v, %v", channel, err)
	}
	if person, err := SetDiscordPerson(t.Context(), conn, "b1", "70351110224678914", "", DiscordAccess{}); err != nil || person.Name != "kestrel" {
		t.Fatalf("allow = %+v, %v", person, err)
	}
	if person, err := SetDiscordPerson(t.Context(), conn, "b1", "70351110224678914", "kestrel", DiscordAccess{Instructions: new(true)}); err != nil || !person.DM || !person.Instructions {
		t.Fatalf("instruct = %+v, %v", person, err)
	}
	if err := DismissDiscordRequest(t.Context(), conn, "b1", "70351110224678914"); err != nil {
		t.Fatal(err)
	}
	want := []string{
		`PATCH /extensions/discord/bots/b1 application/merge-patch+json "discord_bot-b1-4" {"enabled":false}`,
		`DELETE /extensions/discord/bots/b1 application/json "discord_bot-b1-4" `,
		`PUT /extensions/discord/bots/b1/channels/c1 application/json  {"channel_name":"albedos","delivery":"tool","guild_id":"g1","guild_name":"lab","mentions_only":true}`,
		`PUT /extensions/discord/bots/b1/dms/70351110224678914 application/json  {"name":null}`,
		`PUT /extensions/discord/bots/b1/dms/70351110224678914 application/json  {"instructions":true,"name":"kestrel"}`,
		`DELETE /extensions/discord/bots/b1/requests/70351110224678914 application/json  `,
	}
	if strings.Join(seen, "\n") != strings.Join(want, "\n") {
		t.Fatalf("requests:\n%s\nwant:\n%s", strings.Join(seen, "\n"), strings.Join(want, "\n"))
	}
}

func TestDiscordBotsRefuseAnUnknownState(t *testing.T) {
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{"items":[`+strings.Replace(discordBotJSON, `"online"`, `"sleeping"`, 1)+`]}`)
	})
	if bots, err := ListDiscordBots(t.Context(), conn); err == nil {
		t.Fatalf("a bot in an unknown state was listed: %+v", bots)
	}
}

func TestDiscordBotsRequireObservedETag(t *testing.T) {
	requests := 0
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		requests++
		w.WriteHeader(http.StatusPreconditionFailed)
		_, _ = io.WriteString(w, `{"type":"about:blank","title":"Changed","status":412,"code":"precondition_failed","detail":"the bot changed; reload it"}`)
	})
	if _, err := EditDiscordBot(t.Context(), conn, "b1", "", DiscordBotPatch{Enabled: protocol.SetPatch(false)}); err == nil || requests != 0 {
		t.Fatalf("expected unobserved edit rejection without HTTP call, got err=%v requests=%d", err, requests)
	}
	if err := DeleteDiscordBot(t.Context(), conn, "b1", ""); err == nil || requests != 0 {
		t.Fatalf("expected unobserved delete rejection without HTTP call, got err=%v requests=%d", err, requests)
	}
	if _, err := EditDiscordBot(t.Context(), conn, "b1", `"discord_bot-b1-4"`, DiscordBotPatch{Enabled: protocol.SetPatch(false)}); err == nil || requests != 1 {
		t.Fatalf("expected single 412 conflict on edit, got err=%v requests=%d", err, requests)
	}
	if err := DeleteDiscordBot(t.Context(), conn, "b1", `"discord_bot-b1-4"`); err == nil || requests != 2 {
		t.Fatalf("expected single 412 conflict on delete, got err=%v requests=%d", err, requests)
	}
}

func TestDiscordDeletionMustNameWhatItDeleted(t *testing.T) {
	conn := uncheckedConnection(t, func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{"deleted":"someone-else"}`)
	})
	if err := RemoveDiscordDM(t.Context(), conn, "b1", "90351110224678913"); err == nil {
		t.Fatal("a deletion of another person was accepted")
	}
}

// A profile's agent must survive the typed settings adapter both ways: read
// as the daemon lists it, and saved as a merge that removes what the caller
// dropped. A loopback test peer, not a daemon, owns these fixtures.

func TestAgentProfileSettingsRoundTrip(t *testing.T) {
	profile := func(agent any) map[string]any {
		return map[string]any{
			"extension": "acp", "endpoint": nil, "protocol": "responses", "model": "gemini-fixture", "effort": nil,
			"image_edge": nil, "account_id": nil, "account_ids": nil, "project": nil, "location": nil, "has_key": false, "rotation": "failover",
			"agent": agent,
		}
	}
	listed := map[string]any{
		"command":     []string{"agy", "acp"},
		"environment": map[string]any{"KEY": map[string]string{"source": "env", "value": "AGY_KEY"}, "TERM": map[string]string{"source": "literal", "value": "dumb"}},
		"mode":        "plan", "flavor": "antigravity", "models": []string{"gemini-fixture"}, "fallback": "plain",
	}
	var sent []map[string]any
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodGet && r.URL.Path == "/settings" {
			settings := testwire.Settings()
			settings["providers"] = map[string]any{"default_profile": "plain", "profiles": map[string]any{"agy": profile(listed), "plain": profile(nil)}}
			_ = json.NewEncoder(w).Encode(settings)
			return
		}
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		for _, change := range body["profiles"].(map[string]any) {
			sent = append(sent, change.(map[string]any))
		}
		testwire.WriteProblem(w, http.StatusConflict, "profile_exists", "fixture refusal")
	})
	got, err := ProviderProfiles(t.Context(), conn)
	if err != nil {
		t.Fatal(err)
	}
	want := &config.Agent{
		Command: []string{"agy", "acp"}, Mode: "plan", Flavor: config.AgentAntigravity, Models: []string{"gemini-fixture"}, Fallback: "plain",
		Env: map[string]*config.AgentValue{"KEY": {Value: "AGY_KEY", FromEnv: true}, "TERM": {Value: "dumb"}},
	}
	if agent := got.Providers["agy"].Agent; !reflect.DeepEqual(agent, want) {
		t.Fatalf("GET read the agent as %+v", agent)
	}
	if agent := got.Providers["plain"].Agent; agent != nil {
		t.Fatalf("a profile without an agent read %+v", agent)
	}

	// The edit drops a variable, the mode and the models, and keeps the rest.
	edited := got.Providers["agy"]
	edited.Agent = &config.Agent{
		Command: []string{"agy", "acp", "--verbose"}, Flavor: config.AgentAntigravity, Fallback: "plain",
		Env: map[string]*config.AgentValue{"KEY": {Value: "AGY_KEY", FromEnv: true}, "TERM": nil},
	}
	for _, settings := range []config.Settings{edited, got.Providers["plain"]} {
		validated, err := settings.Validate()
		if err != nil {
			t.Fatal(err)
		}
		if err := SaveProvider(t.Context(), conn, settings.ProfileName, validated, got.ETag); err == nil {
			t.Fatal("fixture refused save, adapter accepted it")
		}
	}
	if len(sent) != 2 {
		t.Fatalf("%d saves reached the peer", len(sent))
	}
	wantPatch := map[string]any{
		"command":     []any{"agy", "acp", "--verbose"},
		"environment": map[string]any{"KEY": map[string]any{"source": "env", "value": "AGY_KEY"}, "TERM": nil},
		"mode":        nil, "flavor": "antigravity", "models": nil, "fallback": "plain",
	}
	if !reflect.DeepEqual(sent[0]["agent"], wantPatch) {
		t.Fatalf("the agent was saved as %v", sent[0]["agent"])
	}
	if _, present := sent[1]["agent"]; present {
		t.Fatalf("a profile without an agent sent one: %v", sent[1])
	}
}

func TestAgentProfileNeedsACommandAndVariableNames(t *testing.T) {
	base := config.Settings{Extension: "acp", Model: "fixture", Protocol: "responses"}
	for name, agent := range map[string]config.Agent{
		"no command":    {},
		"blank command": {Command: []string{" "}},
		"bad name":      {Command: []string{"agy"}, Env: map[string]*config.AgentValue{"1KEY": {Value: "v"}}},
		"bad reference": {Command: []string{"agy"}, Env: map[string]*config.AgentValue{"KEY": {Value: "not a name", FromEnv: true}}},
	} {
		settings := base
		settings.Agent = &agent
		if _, err := settings.Validate(); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	settings := base
	settings.Agent = &config.Agent{Command: []string{"agy", "acp"}, Env: map[string]*config.AgentValue{"KEY": {Value: "AGY_KEY", FromEnv: true}, "GONE": nil}}
	if validated, err := settings.Validate(); err != nil || validated.Agent == nil {
		t.Fatalf("a valid agent was refused: %v", err)
	}
}
