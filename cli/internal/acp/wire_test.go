package acp

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"unicode/utf8"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/testutil/property"

	sdk "github.com/coder/acp-go-sdk"
	"github.com/google/jsonschema-go/jsonschema"
	"pgregory.net/rapid"
)

// FuzzParseJSONRPC fuzzes the ACP JSON-RPC 2.0 frame parser along with
// capability and setup parameter decoding.
func FuzzParseJSONRPC(f *testing.F) {
	seeds := []string{
		``,
		`not json`,
		`null`,
		`[]`,
		`{}`,
		`{"jsonrpc":"1.0","id":1,"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"plan":{},"session":{"compaction":{},"notices":{}}}}}`,
		`{"jsonrpc":"2.0","id":"req-1","method":"session/new","params":{"cwd":"/tmp","mcpServers":[]}}`,
		`{"jsonrpc":"2.0","id":"req-2","method":"session/load","params":{"cwd":"/tmp","sessionId":"0194f2a0-1234-7000-8000-000000000001"}}`,
		`{"jsonrpc":"2.0","id":"req-3","method":"session/resume","params":{"cwd":"relative","sessionId":"bad"}}`,
		`{"jsonrpc":"2.0","id":900719925474099312345,"method":"session/prompt","params":{"sessionId":"s1","prompt":[]}}`,
		`{"jsonrpc":"2.0","id":-1,"method":"initialize","params":{"additionalDirectories":["/a","/b"],"replayFrom":{"type":"start"}}}`,
		`{"jsonrpc":"2.0","id":null,"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":true,"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":{"nested":1},"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":[1],"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":[]}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":null}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":"str"}`,
		`{"jsonrpc":"2.0","method":"$/cancel_request","params":{"id":1}}`,
		`{"jsonrpc":"2.0","method":"session/cancel"}`,
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true}}`,
		`{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"bad"}}`,
		`{"jsonrpc":"2.0","id":1,"result":{},"error":{}}`,
		`{"jsonrpc":"2.0","id":1}`,
		`{"jsonrpc":"2.0","result":{}}`,
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}} trailing`,
		"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"text\":\"\xff\xfe\"}}",
		"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\x00\"}",
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{"plan":true,"session":{"compaction":null}}}}`,
	}
	for _, s := range seeds {
		f.Add([]byte(s))
	}

	f.Fuzz(func(t *testing.T, line []byte) {
		if len(line) > 64*1024 {
			return
		}
		req, rpcErr := parse(line)

		if !utf8.Valid(line) || !json.Valid(line) {
			if rpcErr == nil || rpcErr.Code != -32700 {
				t.Fatalf("malformed UTF-8/JSON %q: got err=%+v, want -32700", line, rpcErr)
			}
			return
		}

		if rpcErr != nil {
			switch rpcErr.Code {
			case -32700, -32600, -32602:
			default:
				t.Fatalf("unexpected rpcError code %d for %q", rpcErr.Code, line)
			}
			if rpcErr.Message == "" {
				t.Fatalf("empty rpcError message for %q", line)
			}
			if reason, _ := rpcErr.Data["reason"].(string); reason == "" {
				t.Fatalf("missing rpcError reason for %q", line)
			}
			return
		}

		// Valid parsed JSON-RPC 2.0 message invariants.
		if req.JSONRPC != "2.0" {
			t.Fatalf("accepted non-2.0 message: %+v", req)
		}
		if req.Method == "" {
			if req.ID == nil || (req.Result == nil) == (req.Error == nil) {
				t.Fatalf("accepted invalid JSON-RPC response: %+v", req)
			}
		} else {
			if req.ID != nil {
				var decoded any
				dec := json.NewDecoder(bytes.NewReader(req.ID))
				dec.UseNumber()
				if err := dec.Decode(&decoded); err != nil {
					t.Fatalf("accepted undecodable request ID %q: %v", req.ID, err)
				}
				switch decoded.(type) {
				case string, json.Number:
				default:
					t.Fatalf("accepted non-string/non-number request ID %q (%T)", req.ID, decoded)
				}
			}
			if len(req.Params) > 0 && req.Params[0] != '{' {
				t.Fatalf("accepted non-object params %q", req.Params)
			}
		}

		// Exercise secondary parameter decoders on every accepted message.
		caps := decodeClientCapabilities(req.Params)
		checkClientCapabilities(t, req.Params, caps)

		if setup, setupErr := parseSetup(req); setupErr == nil {
			if !filepath.IsAbs(setup.cwd) {
				t.Fatalf("parseSetup accepted non-absolute cwd %q", setup.cwd)
			}
			if req.Method != methodNew && !fullSessionID(setup.sessionID) {
				t.Fatalf("parseSetup accepted invalid sessionID %q for method %q", setup.sessionID, req.Method)
			}
		}

		_, _ = v2Setup(req)
		var decoded map[string]any
		_ = decodeParams(req.Params, &decoded)
	})
}

func checkClientCapabilities(t *testing.T, params json.RawMessage, got clientCapabilities) {
	t.Helper()
	var raw map[string]any
	if json.Unmarshal(params, &raw) != nil {
		if got.plan || got.compaction || got.notices {
			t.Fatalf("invalid params produced non-zero capabilities: %+v", got)
		}
		return
	}
	cc, _ := raw["clientCapabilities"].(map[string]any)
	_, wantPlan := cc["plan"].(map[string]any)
	session, _ := cc["session"].(map[string]any)
	_, wantCompaction := session["compaction"].(map[string]any)
	_, wantNotices := session["notices"].(map[string]any)
	if got.plan != wantPlan || got.compaction != wantCompaction || got.notices != wantNotices {
		t.Fatalf("decodeClientCapabilities(%s) = %+v, want {plan:%v compaction:%v notices:%v}", params, got, wantPlan, wantCompaction, wantNotices)
	}
}

// Each byte chooses a server name and a wire variant. The model records the
// expected supported subsequence and the first entry that should reject setup.
func FuzzEditorMCPServers(f *testing.F) {
	f.Add([]byte{0, 9, 18, 24})
	f.Add([]byte{1, 0})
	for i := byte(3); i < 8; i++ {
		f.Add([]byte{2, 8 + i})
	}
	f.Fuzz(func(t *testing.T, choices []byte) {
		if len(choices) > 64 {
			choices = choices[:64]
		}
		const canary = "credential-canary"
		var raw []json.RawMessage
		want := []protocol.ACPMCPServer{}
		var skipped []string
		seen := map[string]bool{}
		var badName, badField string
		for _, choice := range choices {
			name := fmt.Sprintf("editor-%d", choice/8)
			server := protocol.ACPMCPServer{Name: name, Command: "/bin/mcp", Args: []string{canary}, Env: []protocol.ACPEnvVariable{{Name: "TOKEN", Value: canary}}}
			wire := map[string]any{"name": name, "command": server.Command, "args": server.Args, "env": server.Env}
			field := ""
			switch choice % 8 {
			case 0:
				want = append(want, server)
			case 1:
				server = protocol.ACPMCPServer{
					Name: name, Type: "http", URL: "http://127.0.0.1/mcp",
					Headers: []protocol.ACPHTTPHeader{{Name: "Authorization", Value: canary}},
				}
				wire = map[string]any{"name": name, "type": server.Type, "url": server.URL, "headers": server.Headers}
				want = append(want, server)
			case 2:
				wire = map[string]any{"name": name, "type": "sse", "url": canary}
				if badName == "" && !seen[name] {
					skipped = append(skipped, fmt.Sprintf("%q", name), "sse")
				}
			case 3:
				field = "command"
				wire[field] = canary
			case 4:
				field = "args"
				wire[field] = []any{nil}
			case 5:
				field = "env"
				wire[field] = []any{map[string]string{"name": canary}}
			case 6:
				field = "type"
				wire[field] = canary
			case 7:
				field = "args"
				delete(wire, field)
			}
			if badName == "" {
				if seen[name] {
					badName, badField = name, "Duplicate"
				} else if field != "" {
					badName, badField = name, field
				}
			}
			seen[name] = true
			item, err := json.Marshal(wire)
			if err != nil {
				t.Fatal(err)
			}
			raw = append(raw, item)
		}
		var diagnostics bytes.Buffer
		a := adapter{diagnostics: &diagnostics}
		got, err := a.decodeMCPServers(raw)
		if badName == "" {
			if err != nil || !reflect.DeepEqual(got, want) {
				t.Fatalf("got %v, %v; want %v", got, err, want)
			}
		} else if err == nil || got != nil || !strings.Contains(err.Message, fmt.Sprintf("%q", badName)) || !strings.Contains(err.Message, badField) || strings.Contains(err.Message, canary) {
			t.Fatalf("expected rejection for %s %s, got %v, %v", badName, badField, got, err)
		}
		log := diagnostics.String()
		if strings.Contains(log, canary) || strings.Count(log, "\n") != len(skipped)/2 {
			t.Fatalf("unexpected diagnostics %q", log)
		}
		for i, line := range strings.Split(strings.TrimSuffix(log, "\n"), "\n") {
			if log != "" && (!strings.Contains(line, skipped[2*i]) || !strings.Contains(line, skipped[2*i+1])) {
				t.Fatalf("unexpected diagnostic %q", line)
			}
		}
	})
}

func TestPinnedSchema(t *testing.T) {
	data, err := os.ReadFile("testdata/acp-schema-v" + sdk.SchemaVersion + ".json")
	if err != nil {
		t.Fatal(err)
	}
	var root map[string]json.RawMessage
	if err := json.Unmarshal(data, &root); err != nil {
		t.Fatal(err)
	}

	s, backend := testSession(t)
	s.settings = app.ACPSettings{
		Models:     []string{"fixture/model", "other/model"},
		Model:      "fixture/model",
		Efforts:    map[string][]string{"fixture/model": {"high"}},
		Effort:     "high",
		Windows:    map[string][]int{"fixture/model": {100000}},
		Strategies: []string{"rolling"},
	}
	s.compactionEnabled = true
	s.usage.window.phase = windowKnown
	s.usage.window.tokens = 200000
	s.io.respond(json.RawMessage("1"), initialize("test"), nil)
	for _, event := range []daemon.StreamEvent{
		{Type: daemon.EventUser, Source: "chat", EntryID: "user", Text: "question"},
		{Type: daemon.EventMessage, EntryID: "message", Text: "answer"},
		{Type: daemon.EventThinking, EntryID: "thought", Text: "thinking"},
		{Type: daemon.EventTool, ProgressCallID: "call", ToolName: "run", ToolStatus: "completed", ToolResult: "done"},
		{Type: daemon.EventTool, ProgressCallID: "failed", ToolName: "run", ToolStatus: "failed", ToolResult: "failed"},
		{Type: daemon.EventUsage, Usage: &daemon.Usage{PromptTokens: new(int64(1000)), Spent: &daemon.Cost{Usd: 0.01, Basis: daemon.BasisCharged}}},
	} {
		if err := s.replay(event); err != nil {
			t.Fatal(err)
		}
	}
	s.update(progressedTool("running"))
	s.compacted(daemon.StreamEvent{Type: daemon.EventCompacted, Sequence: 4, Summary: "kept context"})
	s.notices = true
	s.notice("Warning: MCP server 'gone' is unavailable", "acp-notice-5")
	s.advertiseCommands([]daemon.SessionCommand{{Name: "/research", SkillName: "research", Description: "Research a topic"}})
	s.publishTitle("Test title")
	s.publishTitle("")
	s.update(sdk.SessionUpdatePlan{SessionUpdate: string(updatePlan), Entries: []sdk.PlanEntry{{Content: "Test updates", Priority: "medium", Status: "pending"}}})
	s.observation = buffering
	if err := s.load(request{ID: json.RawMessage("2")}); err != nil {
		t.Fatal(err)
	}
	s.io.respond(json.RawMessage("3"), nil, problem(-32603, "observation_uncertain", "lost"))
	<-s.io.writer.flush()
	responseSchemas := map[float64]string{1: "InitializeResponse", 2: "LoadSessionResponse", 3: "Error"}
	for len(backend.written) > 0 {
		var wire map[string]any
		if err := json.Unmarshal(<-backend.written, &wire); err != nil {
			t.Fatal(err)
		}
		name := ""
		var value any
		switch wire["method"] {
		case "session/update":
			name = "SessionUpdate"
			value = wire["params"].(map[string]any)["update"]
		default:
			id, ok := wire["id"].(float64)
			if !ok {
				t.Fatalf("response has no numeric test ID: %v", wire)
			}
			name = responseSchemas[id]
			if name == "" {
				t.Fatalf("no expected response schema for ID %v", id)
			}
			if name == "Error" {
				value = wire["error"]
			} else {
				value = wire["result"]
			}
		}
		t.Run(name, func(t *testing.T) {
			wrapper := map[string]any{"$defs": root["$defs"], "$ref": "#/$defs/" + name}
			encoded, _ := json.Marshal(wrapper)
			var schema jsonschema.Schema
			if err := json.Unmarshal(encoded, &schema); err != nil {
				t.Fatal(err)
			}
			resolved, err := schema.Resolve(nil)
			if err != nil {
				t.Fatal(err)
			}
			if err := resolved.Validate(value); err != nil {
				t.Fatal(err)
			}
		})
	}
}

// A wire message and the answer the editor must get: none for a
// notification, else the id it carries (null when the line could not name
// one) and the error code, 0 for a result.
type wireCase struct {
	line   string
	id     string
	answer bool
	code   int
}

func drawWireCase(t *rapid.T) wireCase {
	id := rapid.SampledFrom([]string{`1`, `0`, `-3`, `900719925474099312345`, `"request-9"`, `""`, `"ü"`}).Draw(t, "id")
	switch rapid.IntRange(0, 7).Draw(t, "message") {
	case 0:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `,"method":"initialize","params":{"protocolVersion":1}}`, answer: true, id: id}
	case 1:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `,"method":"no/such-method","params":{}}`, answer: true, id: id, code: -32601}
	case 2:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `,"method":"authenticate","params":{"methodId":"terminal"}}`, answer: true, id: id, code: -32602}
	case 3:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `,"method":"initialize","params":{"protocolVersion":-1}}`, answer: true, id: id, code: -32602}
	case 4:
		return wireCase{line: `{"jsonrpc":"2.0","id":` + id + `}`, answer: true, id: "null", code: -32600}
	case 5:
		return wireCase{line: rapid.SampledFrom([]string{`{"jsonrpc": "2.0", "id": 1,`, `not json`, "{\"a\":\"\xff\"}"}).Draw(t, "malformed"), answer: true, id: "null", code: -32700}
	case 6:
		return wireCase{line: `{"jsonrpc":"2.0","id":{"nested":1},"method":"initialize","params":{"protocolVersion":1}}`, answer: true, id: "null", code: -32600}
	default:
		method := rapid.SampledFrom([]string{"$/cancel_request", "x-vendor/unknown", "initialize"}).Draw(t, "notification")
		return wireCase{line: `{"jsonrpc":"2.0","method":"` + method + `","params":{"protocolVersion":1}}`}
	}
}

// TestWireAnswersEachLineInOrderWithoutTheDaemon generates a session of
// requests, notifications, invalid requests, and malformed lines, joins them
// with newlines, and feeds the bytes to the adapter in arbitrary pieces,
// empty writes included, split inside lines and across them. Each request gets
// exactly one answer with its own id, in arrival order; a line that names no
// valid id is answered with id null; a notification gets nothing; and none of
// it may connect to the daemon. An editor that fragments its writes, or a bad
// line, must not desynchronize or close the connection.
func TestWireAnswersEachLineInOrderWithoutTheDaemon(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		cases := rapid.SliceOfN(rapid.Custom(drawWireCase), 1, 12).Draw(t, "lines")
		cases = append([]wireCase{{line: `{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":1}}`, answer: true, id: "0"}}, cases...)
		var stream strings.Builder
		for _, c := range cases {
			stream.WriteString(c.line)
			stream.WriteByte('\n')
		}
		data := []byte(stream.String())
		var pieces [][]byte
		for rest := data; len(rest) > 0; {
			n := rapid.IntRange(0, min(len(rest), 40)).Draw(t, "piece")
			pieces = append(pieces, rest[:n])
			rest = rest[n:]
		}
		reader, writer := io.Pipe()
		go func() {
			for _, piece := range pieces {
				_, _ = writer.Write(piece)
			}
			_ = writer.Close()
		}()
		var output bytes.Buffer
		var dialed atomic.Int32
		connect := func(context.Context, string) (Backend, error) {
			dialed.Add(1)
			return nil, io.EOF
		}
		if err := Run(context.Background(), reader, &output, io.Discard, "test", connect); err != nil {
			t.Fatalf("adapter stopped: %v", err)
		}
		if dialed.Load() != 0 {
			t.Fatal("the adapter connected to the daemon")
		}
		var answers []wireCase
		for line := range strings.SplitSeq(strings.TrimSuffix(output.String(), "\n"), "\n") {
			if line == "" {
				continue
			}
			var message struct {
				ID    json.RawMessage `json:"id"`
				Error *struct {
					Code int `json:"code"`
				} `json:"error"`
				Result json.RawMessage `json:"result"`
			}
			if err := json.Unmarshal([]byte(line), &message); err != nil {
				t.Fatalf("output line %q: %v", line, err)
			}
			answer := wireCase{id: string(message.ID)}
			if message.Error != nil {
				answer.code = message.Error.Code
			}
			answers = append(answers, answer)
		}
		var want []wireCase
		for _, c := range cases {
			if c.answer {
				want = append(want, wireCase{id: c.id, code: c.code})
			}
		}
		if len(answers) != len(want) {
			t.Fatalf("got %d answers %v, want %v", len(answers), answers, want)
		}
		for i := range want {
			if answers[i] != want[i] {
				t.Fatalf("answer %d is %+v, want %+v", i, answers[i], want[i])
			}
		}
	})
}

// A valid prompt block of each kind ACP lets an editor send, with every
// optional field it may carry.
func validBlock(t *rapid.T) map[string]any {
	meta := map[string]any{"source": "editor"}
	switch rapid.SampledFrom([]string{blockText, blockImage, blockResourceLink, blockResource}).Draw(t, "kind") {
	case blockText:
		return map[string]any{"type": blockText, "text": rapid.SampledFrom([]string{"", "hello", "/compact", "ü\n"}).Draw(t, "text"), "_meta": meta}
	case blockImage:
		return map[string]any{"type": blockImage, "mimeType": "image/png", "data": "iVBORw0KGgo=", "uri": "file:///tmp/a.png", "annotations": map[string]any{}}
	case blockResourceLink:
		uri := rapid.SampledFrom([]string{"file:///work/a%20b.go", "file://localhost/work/x", "https://example.com/doc", "mailto:a@b"}).Draw(t, "uri")
		return map[string]any{"type": blockResourceLink, "uri": uri, "name": "a.go", "mimeType": "text/x-go", "title": "A", "description": "d", "size": 12}
	default:
		resource := map[string]any{"uri": "file:///work/a.go", "mimeType": "text/plain"}
		if rapid.Bool().Draw(t, "blob") {
			resource["blob"] = "AAEC"
		} else {
			resource["text"] = "package a"
		}
		return map[string]any{"type": blockResource, "resource": resource}
	}
}

// breakBlock changes one thing the contract refuses, and names it.
func breakBlock(t *rapid.T, block map[string]any) string {
	kind := block["type"].(string)
	required := map[string][]string{blockText: {"text"}, blockImage: {"mimeType", "data"}, blockResourceLink: {"uri", "name"}, blockResource: {"resource"}}[kind]
	choices := []string{"unknown type", "missing type", "required null", "required dropped", "required number"}
	optional := slices.Sorted(maps.Keys(block))
	optional = slices.DeleteFunc(optional, func(key string) bool { return key == "type" || slices.Contains(required, key) })
	if len(optional) > 0 {
		choices = append(choices, "optional mistyped")
	}
	switch kind {
	case blockResourceLink:
		choices = append(choices, "relative file", "file with query", "remote file host", "no scheme", "negative size")
	case blockResource:
		choices = append(choices, "text and blob", "neither text nor blob", "resource not an object")
	}
	choice := rapid.SampledFrom(choices).Draw(t, "break")
	key := rapid.SampledFrom(required).Draw(t, "required key")
	switch choice {
	case "unknown type":
		block["type"] = rapid.SampledFrom([]string{"audio", "Text", ""}).Draw(t, "type")
	case "missing type":
		delete(block, "type")
	case "required null":
		block[key] = nil
	case "required dropped":
		delete(block, key)
	case "required number":
		block[key] = 7
	case "optional mistyped":
		block[rapid.SampledFrom(optional).Draw(t, "optional key")] = []any{1}
	case "relative file":
		block["uri"] = "file:work/a.go"
	case "file with query":
		block["uri"] = "file:///work/a.go?x=1"
	case "remote file host":
		block["uri"] = "file://elsewhere/work/a.go"
	case "no scheme":
		block["uri"] = "/work/a.go"
	case "negative size":
		block["size"] = -1
	case "text and blob":
		resource := block["resource"].(map[string]any)
		resource["text"], resource["blob"] = "a", "AA=="
	case "neither text nor blob":
		resource := block["resource"].(map[string]any)
		delete(resource, "text")
		delete(resource, "blob")
	case "resource not an object":
		block["resource"] = "file:///work/a.go"
	}
	return choice
}

// TestPromptBlocksAreCheckedBeforeAdmission builds prompts of valid blocks of
// every kind, then breaks one constraint in one block. A valid prompt is
// translated block for block, with no ACP field name left for the daemon to
// misread; a prompt with any broken block is refused whole, so nothing is
// admitted from it.
func TestPromptBlocksAreCheckedBeforeAdmission(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		blocks := rapid.SliceOfN(rapid.Custom(validBlock), 1, 4).Draw(t, "blocks")
		broken := ""
		if rapid.Bool().Draw(t, "broken") {
			broken = breakBlock(t, blocks[rapid.IntRange(0, len(blocks)-1).Draw(t, "broken block")])
		}
		raw := make([]json.RawMessage, len(blocks))
		for i, block := range blocks {
			raw[i], _ = json.Marshal(block)
		}
		translated, err := translatePrompt(raw)
		if broken != "" {
			if err == nil {
				t.Fatalf("%s accepted: %s", broken, raw)
			}
			return
		}
		if err != nil || len(translated) != len(raw) {
			t.Fatalf("valid prompt refused: %v %s", err, raw)
		}
		for _, block := range translated {
			var fields map[string]any
			_ = json.Unmarshal(block, &fields)
			for _, acpName := range []string{"mimeType", "_meta"} {
				if _, left := fields[acpName]; left {
					t.Fatalf("block kept the ACP name %s: %s", acpName, block)
				}
			}
		}
	})
}

// TestOnlyASoleExactCompactBlockIsTheCommand generates prompts of zero to
// three blocks around the compact command. Only a prompt that is exactly one
// text block reading /compact runs the command; anything else, a /compact
// beside other text included, goes to the model as written.
func TestOnlyASoleExactCompactBlockIsTheCommand(t *testing.T) {
	texts := []string{"/compact", " /compact ", "/Compact", "/compact now", "compact", "keep this text", ""}
	property.Check(t, func(t *rapid.T) {
		count := rapid.IntRange(0, 3).Draw(t, "blocks")
		raw := make([]json.RawMessage, count)
		exact := 0
		for i := range raw {
			text := rapid.SampledFrom(texts).Draw(t, "text")
			kind := rapid.SampledFrom([]string{blockText, blockText, blockResourceLink}).Draw(t, "kind")
			if kind == blockText && text == "/compact" {
				exact++
			}
			raw[i], _ = json.Marshal(map[string]any{"type": kind, "text": text, "name": text, "uri": "file:///work/a"})
		}
		want := count == 1 && exact == 1
		if got := isCompactPrompt(raw); got != want {
			t.Fatalf("isCompactPrompt(%s) = %v, want %v", raw, got, want)
		}
	})
}

func TestToolDisplayBoundsEscapedJSON(t *testing.T) {
	after := strings.Repeat("\x00", toolDisplayLimit)
	event := daemon.StreamEvent{ToolResult: after, ToolTrace: &daemon.ToolTrace{Changes: []daemon.FileChange{{Path: "new", Kind: "diff", NewText: &after}}}}
	encoded, err := json.Marshal(toolDisplay(event))
	if err != nil || len(encoded) > toolDisplayLimit || !strings.Contains(string(encoded), toolTruncationMarker) {
		t.Fatalf("unbounded display: %d, %v", len(encoded), err)
	}
}

func TestToolDisplayOldTraceAndMixedEvidence(t *testing.T) {
	event := daemon.StreamEvent{ToolTrace: &daemon.ToolTrace{Activities: []daemon.ToolActivity{{Kind: "read", Target: "file"}}, Changes: []daemon.FileChange{{Path: "file", Kind: "diff", Diff: "@@ -1 +1 @@"}}}}
	display := toolDisplay(event)
	if display.ToolKind != sdk.ToolKindOther {
		t.Fatal(display)
	}
	encoded, err := json.Marshal(display)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(encoded), `"type":"diff"`) || !strings.Contains(string(encoded), "snapshots unavailable") {
		t.Fatal(string(encoded))
	}
}
