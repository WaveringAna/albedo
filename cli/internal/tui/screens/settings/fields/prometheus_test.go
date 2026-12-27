package fields

import (
	"encoding/json"
	"net/http"
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil"
	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/tui/screens/settings"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"
)

// A running listener can already have a pending stop. Toggle the requested
// state, not the startup result, and never send that result back to the daemon.
func TestPrometheusEditsOnlyTheSharedRequest(t *testing.T) {
	conn := testutil.AttachDaemon(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPatch || r.URL.Path != "/settings/ui" || r.Header.Get("If-Match") != `"ui-a"` {
			t.Errorf("unexpected %s %s If-Match %s", r.Method, r.URL.Path, r.Header.Get("If-Match"))
		}
		var patch map[string]*bool
		if err := json.NewDecoder(r.Body).Decode(&patch); err != nil || len(patch) != 1 || patch["prometheus"] == nil {
			t.Errorf("expected only a boolean prometheus patch, got %v (%v)", patch, err)
		}
		ui := map[string]any{"thinking": true, "tools": true, "dismissed_notices": []string{}, "prometheus": patch["prometheus"], "prometheus_status": "running"}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"group": "ui", "resource": map[string]any{"url": "/settings/ui", "etag": `"ui-b"`, "value": ui},
			"application": map[string]any{"composition_changed": false, "validation": "not_applicable", "warnings": []any{}},
		})
	})
	property.Check(t, func(rt *rapid.T) {
		enabled := rapid.Bool().Draw(rt, "enabled")
		ui := daemon.UIPreferences{ETag: `"ui-a"`, Prometheus: &enabled, PrometheusStatus: "running"}
		if rapid.Bool().Draw(rt, "missing preference") {
			ui.Prometheus = nil
		}
		if rapid.Bool().Draw(rt, "missing status") {
			ui.PrometheusStatus = ""
		}
		m := ForDestination(conn, settings.PrometheusMetrics, nil, nil)
		m.SetSize(100, 24)
		m, _ = m.Update(LoadedMsg{Gen: m.Generation, UI: ui})
		reset := tea.KeyPressMsg{Code: 'x', Mod: tea.ModCtrl}
		key := rapid.SampledFrom([]tea.KeyPressMsg{{Code: tea.KeyEnter}, {Code: tea.KeyRight}, reset}).Draw(rt, "key")
		m, cmd := m.Update(key)
		if ui.Prometheus == nil || ui.PrometheusStatus == "" {
			if m.HasVisibleRows() || m.Saving {
				rt.Fatal("offered a metrics edit without daemon support")
			}
			return
		}
		if cmd == nil {
			rt.Fatal("no save requested")
		}
		m, _ = m.Update(cmd())
		want := !enabled && key != reset
		if m.Error != "" || m.UI.ETag != `"ui-b"` || m.UI.PrometheusStatus != "running" || m.UI.Prometheus == nil || *m.UI.Prometheus != want {
			rt.Fatalf("want requested %t with running listener, got %+v, error %q", want, m.UI, m.Error)
		}
	})
}
