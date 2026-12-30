package modelpicker

import (
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalclient/chrome"
)

// NameStyle controls how model and reasoning names are formatted.
type NameStyle int

const (
	NamesIDs NameStyle = iota
	NamesLowercase
	NamesPretty
)

func (s NameStyle) ModelLabel(model daemon.Model) string {
	return s.ModelLabelAmong(model, nil)
}

func (s NameStyle) ModelLabelAmong(model daemon.Model, provider []daemon.Model) string {
	return s.modelLabel(model, sharedShortID(chrome.ShortModelID(model.ID), model.ID, provider))
}

func (s NameStyle) modelLabel(model daemon.Model, shared bool) string {
	if label := strings.TrimSpace(model.Label); label != "" && label != model.ID && s != NamesIDs {
		return s.nameCase(label)
	}
	name := chrome.ShortModelID(model.ID)
	if shared {
		name = model.ID
	}
	if s == NamesIDs {
		return name
	}
	return s.nameCase(name)
}

func sharedShortID(short, id string, provider []daemon.Model) bool {
	for _, other := range provider {
		if other.ID != id && chrome.ShortModelID(other.ID) == short {
			return true
		}
	}
	return false
}

// ReasoningName formats a reasoning level according to the selected name style.
func (s NameStyle) ReasoningName(level string) string {
	switch {
	case level == "":
		return s.nameCase("Provider default")
	case s == NamesIDs:
		return level
	case level == "xhigh":
		return s.nameCase("Extra high")
	}
	first, size := utf8.DecodeRuneInString(level)
	return s.nameCase(string(unicode.ToUpper(first)) + level[size:])
}

// ReasoningValue formats the effective reasoning level for a selection.
func (s NameStyle) ReasoningValue(choice, modelDefault, profile string) string {
	if choice == "" {
		return "Previous setting"
	}
	return s.ReasoningName(ReasoningEffort(choice, modelDefault, profile))
}

// LevelJoin separates a model name from its reasoning level. Only IDs use a
// colon, because display names can contain spaces.
func (s NameStyle) LevelJoin() string {
	if s == NamesIDs {
		return ":"
	}
	return " · "
}

func (s NameStyle) effortChoiceLabel(choice string) string {
	switch choice {
	case "inherit", "default":
		return s.nameCase("Default")
	case "":
		return s.nameCase("Previous setting")
	default:
		return s.ReasoningName(choice)
	}
}

// words around names, like "Provider default", take the case the names do.
func (s NameStyle) nameCase(text string) string {
	if s == NamesPretty {
		return text
	}
	return strings.ToLower(text)
}

// ProfileEffort reports whether level is an explicit profile reasoning override.
func ProfileEffort(level string) bool {
	return level != "" && level != "inherit" && level != "default"
}

// ReasoningEffort resolves a session effort choice against model and profile defaults.
func ReasoningEffort(choice, modelDefault, profile string) string {
	switch choice {
	case "inherit":
		if ProfileEffort(profile) {
			return profile
		}
		return modelDefault
	case "default":
		return modelDefault
	default:
		return choice
	}
}

// ReasoningSource describes where a resolved reasoning effort comes from.
func ReasoningSource(choice, modelDefault, profile, name, source string) string {
	switch choice {
	case "":
		return "Previous setting; choose Default to follow current defaults"
	case "inherit":
		if ProfileEffort(profile) {
			return "From " + name + " profile"
		}
	case "default":
	default:
		return "Override for this session"
	}
	if source == "albedo" {
		return "Albedo fallback"
	}
	if modelDefault == "" {
		return "Chosen by the provider"
	}
	return "Model default"
}

// LevelChoices returns the selectable reasoning choices, keeping defaultLevel present.
func LevelChoices(levels []string, defaultLevel string) []string {
	choices := slices.Clone(levels)
	if defaultLevel == "" {
		return append([]string{"inherit"}, choices...)
	}
	if !slices.Contains(choices, defaultLevel) {
		choices = append(choices, defaultLevel)
	}
	return choices
}

// effortSteps are the levels that fill a square. None and off fill nothing.
func effortSteps(levels []string) []string {
	return slices.DeleteFunc(slices.Clone(levels), func(l string) bool { return l == "none" || l == "off" })
}
