package fields

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"albedo/cli/internal/testutil"
)

func TestSessionFilterPreferenceKeepsTheOtherKeysAndTheDefault(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = Preferences{}
	path := filepath.Join(home, prefsFile)
	if err := os.WriteFile(path, []byte(`{"theme":"dusk"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	tokens := func(p Preferences) string { return strings.Join(p.SessionFilterValue().Tokens(), " ") }
	for _, step := range []struct{ saved, tokens, file string }{
		{`"-is:archived"`, "-is:archived", `"sessionFilter": "-is:archived"`},
		{`""`, "", `"sessionFilter": ""`},
		{`null`, "-is:children -is:empty", ""},
	} {
		saved, err := saveTerminalPref(prefsSessionKey, json.RawMessage(step.saved))
		if err != nil {
			t.Fatal(err)
		}
		prefs = saved
		LoadPrefs()

		data := testutil.ReadFile(t, path)
		if tokens(prefs) != step.tokens || !strings.Contains(string(data), `"theme": "dusk"`) || (step.file != "") != strings.Contains(string(data), "sessionFilter") || !strings.Contains(string(data), step.file) {
			t.Fatalf("after saving %s: filter %q, file %s", step.saved, tokens(prefs), data)
		}
	}
}

func TestConfigFormAllowsEmptySessionFilterAndNullReadsAsDefault(t *testing.T) {
	home := t.TempDir()
	t.Setenv("ALBEDO_HOME", home)
	before := prefs
	t.Cleanup(func() { prefs = before })
	prefs = Preferences{}

	if err := os.WriteFile(filepath.Join(home, prefsFile), []byte(`{"sessionFilter": null}`), 0o600); err != nil {
		t.Fatal(err)
	}
	LoadPrefs()
	if prefs.SessionFilter != nil || strings.Join(prefs.SessionFilterValue().Tokens(), " ") != defaultSessionFilter {
		t.Fatalf("null sessionFilter in tui.json should keep default, got %v (%q)", prefs.SessionFilter, prefs.SessionFilterValue().Tokens())
	}

	for _, saved := range []string{`"-is:worktree"`, `"-is:worktree -is:empty"`} {
		if err := os.WriteFile(filepath.Join(home, prefsFile), []byte(`{"sessionFilter": `+saved+`}`), 0o600); err != nil {
			t.Fatal(err)
		}
		LoadPrefs()
		if prefs.SessionFilter != nil || strings.Join(prefs.SessionFilterValue().Tokens(), " ") != defaultSessionFilter {
			t.Fatalf("legacy sessionFilter %s should keep default, got %v (%q)", saved, prefs.SessionFilter, prefs.SessionFilterValue().Tokens())
		}
	}

	section := terminalSection()
	setting := section.Fields[1]
	form := newConfigForm(configPlace{section: section, setting: setting})
	if problem := form.problem(); problem != "" {
		t.Fatalf("empty session filter should be allowed, got problem %q", problem)
	}
}
