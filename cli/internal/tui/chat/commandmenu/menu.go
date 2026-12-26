// Package commandmenu handles composer commands and skill completions.
package commandmenu

import (
	"cmp"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

type ChatCommand struct {
	Name        string
	Description string
}

var CommonCommands = []ChatCommand{
	{Name: "/a", Description: "browse sessions"},
	{Name: "/t", Description: "show or hide thinking"},
	{Name: "/v", Description: "show tool calls as cards with their code and output"},
	{Name: "/status", Description: "show state, workspace and usage"},
	{Name: "/q", Description: "quit"},
}

const AccountsDescription = "sign in or add an API key"

var AppCommands = []ChatCommand{
	{Name: "/link", Description: "review linked workspace groups and confirm merges"},
	{Name: "/ttl", Description: "show provider cache policy"},
	{Name: "/quota", Description: "show recorded provider quota"},
	{Name: "/usage", Description: "show provider usage today and by day"},
	{Name: "/stats", Description: "see what we've done together, this year or all time"},
	{Name: "/wrapped", Description: "replay the year's albedo wrapped, or another year's: /wrapped 2026"},
	{Name: "/requests", Description: "show diagnostics for provider requests"},
	{Name: "/raise-cap", Description: "raise or restore the model context cap"},
	{Name: "/effort", Description: "choose reasoning effort"},
	{Name: "/tier", Description: "choose the provider tier"},
	{Name: "/reload", Description: "apply selected configuration and refresh models"},
	{Name: "/compact-at", Description: "show or set this session's compaction window"},
	{Name: "/live-output", Description: "show or choose how this session's replies stream"},
	{Name: "/compact", Description: "compact saved conversation context"},
	{Name: "/kernel", Description: "upgrade or restart the session kernel"},
	{Name: "/model", Description: "choose a model"},
	{Name: "/context", Description: "show prepared context"},
	{Name: "/accounts", Description: AccountsDescription},
	{Name: "/login", Description: "same as /accounts"},
	{Name: "/new", Description: "start a new coding session"},
	{Name: "/persona", Description: "change this session’s persona"},
	{Name: "/personas", Description: "browse personas and edit in $EDITOR"},
	{Name: "/sessions", Description: "switch to another session"},
	{Name: "/agents", Description: "watch and message this session's agents (ctrl+o)"},
	{Name: "/extensions", Description: "turn extensions on or off for all sessions or this session"},
	{Name: "/skills", Description: "view loaded skills and change their defaults"},
	{Name: "/instructions", Description: "view AGENTS.md and other instruction files"},
	{Name: "/mcp", Description: "configure MCP servers and sign in"},
	{Name: "/webhooks", Description: "configure signed webhooks and agent access"},
	{Name: "/export", Description: "save a redacted copy of this session"},
	{Name: "/discord", Description: "give sessions Discord bots: channels, DMs and invites"},
	{Name: "/settings", Description: "browse connections, agent settings and preferences"},
	{Name: "/config", Description: "edit all declared settings"},
	{Name: "/tree", Description: "rewind this session to before a user message"},
	{Name: "/fork", Description: "branch this session from a history checkpoint"},
	{Name: "/btw", Description: "ask a side question without interrupting this session"},
	{Name: "/cd", Description: "move this session to another folder or ssh host"},
}

type Model struct {
	// choiceNotes describe a command's argument choices one by one, in place
	// of the argument's description.
	choiceNotes map[string]map[string]string
	// hidden are app commands the daemon cannot serve.
	hidden    map[string]bool
	catalog   []daemon.SessionCommand
	dismissed menuDismissal
	selected  int
}

// menuDismissal is the popup Escape closed: the draft, and the cursor when the
// popup completes a $mention, since one draft can hold several. A slash
// command completes the whole draft, so its dismissal ignores the cursor.
type menuDismissal struct {
	input  string
	cursor int
}

func dismissalAt(input string, cursor int) menuDismissal {
	if strings.HasPrefix(input, "/") {
		cursor = -1
	}
	return menuDismissal{input: input, cursor: cursor}
}

func New() Model {
	return Model{}
}

// Hide leaves app commands out of the menu, for a daemon without them.
func (m *Model) Hide(names ...string) {
	if m.hidden == nil {
		m.hidden = map[string]bool{}
	}
	for _, name := range names {
		m.hidden[name] = true
	}
}

// SetCatalog replaces the session's available commands.
func (m *Model) SetCatalog(commands []daemon.SessionCommand) { m.catalog = slices.Clone(commands) }

// SetChoiceNotes describes each argument choice of command by its own note.
func (m *Model) SetChoiceNotes(command string, notes map[string]string) {
	if m.choiceNotes == nil {
		m.choiceNotes = map[string]map[string]string{}
	}
	m.choiceNotes[command] = notes
}

// Recognizes reports whether typed arguments are supported by a command.
func (m *Model) Recognizes(name string, hasArguments bool) bool {
	return slices.ContainsFunc(m.catalog, func(c daemon.SessionCommand) bool { return c.Name == name && (!hasArguments || len(c.Arguments) > 0) })
}

// InputCommand finds a command that must be submitted as session input.
func (m *Model) InputCommand(name string) (daemon.SessionCommand, bool) {
	for _, command := range m.catalog {
		if command.Name == name && command.Delivery == "input" {
			return command, true
		}
	}
	return daemon.SessionCommand{}, false
}

// HasPage reports whether a command opens a page.
func (m *Model) HasPage(name string) bool {
	return slices.ContainsFunc(m.catalog, func(c daemon.SessionCommand) bool { return c.Name == name && c.Page != nil && *c.Page })
}

// SelectVisible selects a popup row, relative to the visible window.
func (m *Model) SelectVisible(input string, cursor, row int) {
	matches := m.Matches(input, cursor)
	start, end := m.Window(len(matches))
	if i := start + row; i >= start && i < end {
		m.selected = i
	}
}

// ScrollVisible scrolls only when the pointer is over a popup row.
func (m *Model) ScrollVisible(input string, cursor, row, direction int) bool {
	matches := m.Matches(input, cursor)
	start, end := m.Window(len(matches))
	if row < 0 || row >= end-start {
		return false
	}
	if direction > 0 {
		m.selected = min(len(matches)-1, m.selected+1)
	}
	if direction < 0 {
		m.selected = max(0, m.selected-1)
	}
	return true
}

func (m *Model) Matches(input string, cursor int) []ChatCommand {
	if cursor < 0 || m.dismissed == dismissalAt(input, cursor) {
		return nil
	}
	if !strings.HasPrefix(input, "/") {
		return m.skillMentionMatches(input, cursor)
	}
	if strings.Contains(input, "\n") {
		return nil
	}
	if name, rest, ok := strings.Cut(input, " "); ok {
		return m.argumentMatches(input, name, rest)
	}
	return m.commandMatches(input)
}

func (m *Model) skillMentionMatches(input string, cursor int) []ChatCommand {
	mention, ok := skillMentionAt(input, cursor)
	if !ok {
		return nil
	}
	var matches []ChatCommand
	for _, command := range m.catalog {
		if command.SkillName != "" && strings.HasPrefix(command.SkillName, mention.prefix) {
			matches = append(matches, ChatCommand{Name: "$" + command.SkillName, Description: command.Description})
		}
	}
	return matches
}

func (m *Model) argumentMatches(input, name, rest string) []ChatCommand {
	words := strings.Fields(rest)
	argumentIndex := len(words)
	partial := ""
	if rest != "" && !strings.HasSuffix(rest, " ") {
		argumentIndex--
		partial = words[argumentIndex]
	}
	prefix := strings.TrimSuffix(input, partial)
	seen := make(map[string]bool)
	var direct, others []ChatCommand
	for _, command := range m.catalog {
		if command.Name != name || argumentIndex >= len(command.Arguments) {
			continue
		}
		direct, others = appendArgumentChoices(command.Arguments[argumentIndex], m.choiceNotes[name], input, prefix, partial, seen, direct, others)
	}
	return append(direct, others...)
}

func appendArgumentChoices(argument daemon.CommandArgument, notes map[string]string, input, prefix, partial string, seen map[string]bool, direct, others []ChatCommand) ([]ChatCommand, []ChatCommand) {
	description := argument.Description
	if description == "" {
		description = argument.Name
	}
	for _, choice := range argument.Choices {
		if seen[choice] || !strings.HasPrefix(choice, partial) {
			continue
		}
		seen[choice] = true
		match := ChatCommand{Name: prefix + choice, Description: cmp.Or(notes[choice], description)}
		if match.Name == input {
			direct = append(direct, match)
		} else {
			others = append(others, match)
		}
	}
	return direct, others
}

func (m *Model) commandMatches(input string) []ChatCommand {
	all := slices.DeleteFunc(slices.Clone(AppCommands), func(c ChatCommand) bool { return m.hidden[c.Name] })
	for _, cmd := range m.catalog {
		all = append(all, ChatCommand{
			Name:        cmd.Name,
			Description: cmd.Description,
		})
	}
	all = append(all, CommonCommands...)

	// De-duplicate by name (last occurrence wins), placing exact match first.
	seen := make(map[string]bool, len(all))
	var direct, others []ChatCommand
	for _, cmd := range slices.Backward(all) {
		if seen[cmd.Name] {
			continue
		}
		seen[cmd.Name] = true
		if cmd.Name == input {
			direct = append(direct, cmd)
		} else if strings.HasPrefix(cmd.Name, input) {
			others = append(others, cmd)
		}
	}
	slices.Reverse(others)
	return append(direct, others...)
}

// OnKey handles navigation within the command popup. Returns true if consumed.
func (m *Model) OnKey(msg tea.KeyPressMsg, input string, cursor int, replace func(string, int), submit func(string)) bool {
	matches := m.Matches(input, cursor)
	if len(matches) == 0 {
		return false
	}

	idx := max(0, min(m.selected, len(matches)-1))
	// Outside a slash command, the matches complete the $mention at the cursor.
	if !strings.HasPrefix(input, "/") && (msg.String() == "tab" || msg.String() == "enter") {
		mention, _ := skillMentionAt(input, cursor)
		runes := []rune(input)
		if msg.String() == "enter" && string(runes[mention.start:mention.end]) == matches[idx].Name {
			return false
		}
		name := matches[idx].Name
		if mention.end == len(runes) {
			name += " "
		}
		replace(string(runes[:mention.start])+name+string(runes[mention.end:]), mention.start+len([]rune(name)))
		return true
	}

	switch msg.String() {
	case "esc":
		m.dismissed = dismissalAt(input, cursor)
	case "up":
		if idx > 0 {
			m.selected = idx - 1
		}
	case "down":
		if idx < len(matches)-1 {
			m.selected = idx + 1
		}
	case "tab":
		replace(matches[idx].Name, len([]rune(matches[idx].Name)))
	case "enter":
		submit(matches[idx].Name)
	default:
		m.selected = 0
		return false
	}
	return true
}

func (m *Model) Window(count int) (int, int) {
	idx := max(0, min(m.selected, count-1))
	return max(0, idx-3), min(count, max(4, idx+1))
}

func (m *Model) View(input string, cursor, width int) string {
	matches := m.Matches(input, cursor)
	if len(matches) == 0 {
		return ""
	}

	idx := max(0, min(m.selected, len(matches)-1))
	start, end := m.Window(len(matches))

	var b strings.Builder
	for i := start; i < end; i++ {
		cmd := matches[i]
		desc := ansi.Truncate(cmd.Name+"  "+chrome.DefaultStyles.Faint.Render(cmd.Description), max(0, width-2), "…")
		if i == idx {
			b.WriteString(chrome.SelectedLine(chrome.SelectBar()+" "+desc, 0))
		} else {
			b.WriteString("  ")
			b.WriteString(desc)
		}
		b.WriteByte('\n')
	}
	return b.String()
}
