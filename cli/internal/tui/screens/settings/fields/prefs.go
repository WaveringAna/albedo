package fields

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"

	sessionlist "albedo/cli/internal/tui/screens/pickers/sessions"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"
)

// Preferences are terminal-specific values stored in tui.json.
type Preferences struct {
	// SessionFilter is the tokens the session list starts from while its
	// search is empty; nil is the default, and an empty one filters nothing.
	SessionFilter *string
	Names         NameStyle
}

const defaultSessionFilter = sessionlist.DefaultFilter

// SessionFilterValue is the filter the session list starts from while its search is empty.
func (p Preferences) SessionFilterValue() daemon.SessionFilter {
	tokens := defaultSessionFilter
	if p.SessionFilter != nil {
		tokens = *p.SessionFilter
	}
	_, filter := daemon.ParseSessionQuery(tokens)
	return filter
}

type NameStyle int

const (
	NamesIDs NameStyle = iota
	NamesLowercase
	NamesPretty
)

var nameStyleNames = [...]string{"ids", "lowercase", "names"}

func (s NameStyle) String() string { return nameStyleNames[s] }

// /config shows each style by how it writes one model
var nameStyleExamples = [...]string{"claude-opus-5-5", "claude opus 5.5", "Claude Opus 5.5"}

// an unknown name reads as ids, the default
func parseNameStyle(names []string, name string) NameStyle {
	return NameStyle(max(0, slices.Index(names, name)))
}

var prefs Preferences

const configTerminal daemon.SettingCategory = "terminal"

const (
	prefsFile       = "tui.json"
	prefsModelNames = "model names"
	prefsDisplayKey = "display"
	prefsSessionKey = "sessions"
)

func prefsPath() string { return filepath.Join(config.HomeDir(), prefsFile) }

func LoadPrefs() { prefs = prefsFrom(readPrefFields()) }

func readPrefFields() map[string]json.RawMessage {
	data, err := os.ReadFile(prefsPath())
	if err != nil {
		return nil
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(data, &fields) != nil {
		return nil
	}
	return fields
}

func prefsFrom(fields map[string]json.RawMessage) Preferences {
	var names string
	_ = json.Unmarshal(fields["modelNames"], &names)
	p := Preferences{Names: parseNameStyle(nameStyleNames[:], names)}
	var filter *string
	if json.Unmarshal(fields["sessionFilter"], &filter) == nil {
		p.SessionFilter = currentSessionFilter(filter)
	}
	return p
}

// currentSessionFilter lets old built-in defaults follow the current default.
func currentSessionFilter(filter *string) *string {
	if filter == nil {
		return nil
	}
	switch strings.TrimSpace(*filter) {
	case "-is:worktree", "-is:worktree -is:empty":
		return nil
	default:
		return filter
	}
}

// keeps keys it doesn't know, because other versions share the file
func savePrefs(p Preferences) error {
	fields := readPrefFields()
	if fields == nil {
		fields = map[string]json.RawMessage{}
	}
	delete(fields, "modelNames")
	if p.Names != NamesIDs {
		raw, err := json.Marshal(p.Names.String())
		if err != nil {
			return err
		}
		fields["modelNames"] = raw
	}
	delete(fields, "sessionFilter")
	if p.SessionFilter != nil {
		raw, err := json.Marshal(*p.SessionFilter)
		if err != nil {
			return err
		}
		fields["sessionFilter"] = raw
	}
	data, err := json.MarshalIndent(fields, "", "  ")
	if err != nil {
		return err
	}
	path := prefsPath()
	if err = os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+prefsFile+"-")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(tmp.Name()) }()
	if _, err = tmp.Write(append(data, '\n')); err != nil {
		_ = tmp.Close()
		return err
	}
	if err = tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

func terminalSection() daemon.ExtensionSettingsSection {
	var saved daemon.SettingValue
	if prefs.Names != NamesIDs {
		saved.Map = map[string]string{prefsModelNames: nameStyleExamples[prefs.Names]}
	}
	var savedFilter daemon.SettingValue
	savedFilter.Text = prefs.SessionFilter
	return daemon.ExtensionSettingsSection{
		Name:        prefsFile,
		Label:       "display",
		Category:    configTerminal,
		Description: "Applies to this terminal client only.",
		Fields: []daemon.ExtensionSetting{{
			Key:         prefsDisplayKey,
			Label:       "names",
			Description: "Model and reasoning levels by ID or name, in lowercase or as written.",
			Kind:        daemon.SettingChoices,
			Rows:        []protocol.DeclaredSettingRow{{Name: prefsModelNames, Unset: nameStyleExamples[NamesIDs]}},
			Options:     nameStyleExamples[1:],
			Saved:       saved,
		}, {
			Key:         prefsSessionKey,
			Label:       "session filter",
			Description: "Default search terms for the session list while its search is empty, such as -is:children -is:empty. Typing a search uses only the tokens you type, and is:children drops the default too, so it never hides a match. Clear the field to start without a filter. Press ctrl+x to restore -is:children -is:empty.",
			Kind:        daemon.SettingText,
			AllowEmpty:  true,
			Default:     daemon.SettingValue{Text: new(defaultSessionFilter)},
			Saved:       savedFilter,
		}},
	}
}

func saveTerminalPref(key string, value json.RawMessage) (Preferences, error) {
	p := prefs
	if key == prefsSessionKey {
		p.SessionFilter = nil
		_ = json.Unmarshal(value, &p.SessionFilter)
		return p, savePrefs(p)
	}
	var picks map[string]string
	_ = json.Unmarshal(value, &picks)
	p.Names = parseNameStyle(nameStyleExamples[:], picks[prefsModelNames])
	return p, savePrefs(p)
}

// CurrentPreferences returns the preferences in use by the terminal client.
func CurrentPreferences() Preferences { return prefs }

// SetPreferences applies a snapshot of terminal preferences.
func SetPreferences(p Preferences) { prefs = p }
