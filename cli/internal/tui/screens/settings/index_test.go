package settings

import (
	"testing"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/testutil/tuishots"
)

func init() {
	tool := daemon.SignIn{ID: "honcho", Label: "Honcho", Kind: "service", Detail: "conversation memory", Flows: []string{"browser"}}
	index := func(query string) func(int, int) string {
		return func(w, h int) string {
			m := NewIndex(true)
			m.panes = extensionPanes([]daemon.GlobalExtension{{ID: "honcho", Enabled: true}}, []daemon.ExtensionSettingsSection{{Name: "honcho", Label: "Honcho", Fields: []daemon.ExtensionSetting{{Key: "workspace"}}}}, daemon.SignIns{Providers: []daemon.SignIn{tool}}, true)
			m.setDestinations(true)
			m.SetSize(w, h)
			for _, key := range tuishots.TypedKeys(query) {
				m, _ = m.Update(key)
			}
			return m.Page().Render(w, h, chrome.PageChrome())
		}
	}
	tuishots.Register("settings",
		tuishots.State{Name: "index", View: index("")},
		tuishots.State{Name: "find-tool", View: index("honcho")},
		tuishots.State{Name: "no-match", View: index("qqqq")},
	)
}

func TestShotGallery(t *testing.T)                   { tuishots.RenderGallery(t) }
func TestEveryShotStateFitsItsTerminal(t *testing.T) { tuishots.CheckFits(t) }
