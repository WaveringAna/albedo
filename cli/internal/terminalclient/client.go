// Package terminalclient owns the Bubble Tea event loop, screen routing and
// terminal frame. Each mounted screen keeps its own input and request state.
package terminalclient

import (
	"image"
	"strings"
	"time"

	"github.com/charmbracelet/x/ansi"

	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalui"

	"bloomfx.dev/bloom/anim"
	tea "charm.land/bubbletea/v2"
)

type Route int

const (
	Chat Route = iota
	Sessions
	Models
	Extensions
	Tree
	Context
	Page
	Accounts
	Capabilities
	Webhooks
	Discord
	Config
	Agents
	Folders
	Quota
	Usage
	Settings
	PersonaPicker
	PersonasPage
	Stats
	Wrapped
	Export
	Computers
	RouteCount
)

// Screen binds a model's three terminal operations to the same route.
type Screen struct {
	Keys   func(int, chrome.FooterRenderer) string
	Page   func(chrome.FooterRenderer) terminalui.Page
	Draw   func(chrome.FooterRenderer) string
	Input  func(tea.Msg) tea.Cmd
	Resize func(int, int)
}

func BindPage[T any, P interface {
	*T
	Update(tea.Msg) (T, tea.Cmd)
	PageWithFooter(chrome.FooterRenderer) terminalui.Page
	Keys(int, chrome.FooterRenderer) string
	SetSize(int, int)
}](p P) Screen {
	return Screen{Keys: p.Keys, Page: p.PageWithFooter, Resize: p.SetSize, Input: func(msg tea.Msg) tea.Cmd {
		next, cmd := p.Update(msg)
		*p = next
		return cmd
	}}
}

type Workspace interface {
	Start() tea.Cmd
	Route() Route
	Receive(tea.Msg) (bool, tea.Cmd)
	Size(int, int)
	WindowTitle() string
	// ProgramStatus is what the program tells the terminal it is doing, nil
	// when it does not know.
	ProgramStatus() *tea.ProgramStatus
	Overlay(string) string
	PointerModal() bool
	DialogHints() []chrome.Hint
	DialogShortcut(x, y int) (string, int)
	// OpenLink opens url in the browser when it is a link the current screen
	// offers, and is nil otherwise. A name from elsewhere can hold any link.
	OpenLink(url string) tea.Cmd
	// Widths is how the terminal measures text.
	Widths() ansi.Method
	Attached() *Client
}

type Client struct {
	painted                  *tea.View
	footerSpans              []chrome.FooterSpan
	rowPick                  *terminalui.RowPick
	theme                    func() terminalui.Chrome
	workspace                Workspace
	screens                  [RouteCount]Screen
	entrance                 anim.Presence
	width, height            int
	side, top                int
	detailBounds             image.Rectangle
	detailOffset             int
	detailRoute              Route
	keysOffset, keysSelected int
	keysOpen                 bool
	focused                  bool
}

func New(workspace Workspace, screens [RouteCount]Screen, theme func() terminalui.Chrome) *Client {
	return &Client{workspace: workspace, screens: screens, theme: theme, focused: true}
}

func (c *Client) Init() tea.Cmd { return c.workspace.Start() }

func (c *Client) visible() *Client {
	for c.workspace.Attached() != nil {
		c = c.workspace.Attached()
	}
	return c
}

// Dispatch also serves attached daemons. Only the outermost client schedules
// presentation frames, so a forwarded message cannot start a second animation.
func (c *Client) Dispatch(msg tea.Msg) tea.Cmd {
	c.painted = nil
	host := c.visible()
	host.rowPick = nil
	host.footerSpans = nil
	if wheel, ok := msg.(tea.MouseWheelMsg); ok {
		route := c.visible().workspace.Route()
		if route != Chat && route != Sessions && route != Agents && route != Folders { // These screens use the pointer position.
			switch wheelDelta(wheel.Button) {
			case -1:
				msg = tea.KeyPressMsg{Code: tea.KeyUp}
			case 1:
				msg = tea.KeyPressMsg{Code: tea.KeyDown}
			}
		}
	}
	if handled, cmd := c.workspace.Receive(msg); handled {
		return cmd
	}
	if size, ok := msg.(tea.WindowSizeMsg); ok {
		c.width, c.height = size.Width, size.Height
		c.workspace.Size(size.Width, size.Height)
		for _, s := range c.screens {
			s.Resize(size.Width, size.Height)
		}
		return nil
	}
	return c.screens[c.workspace.Route()].Input(msg)
}

func (c *Client) handleDetailWheel(host *Client, msg tea.Msg) bool {
	wheel, ok := msg.(tea.MouseWheelMsg)
	if !ok || host.workspace.PointerModal() || host.detailRoute != host.workspace.Route() || !image.Pt(wheel.X, wheel.Y).In(host.detailBounds) {
		return false
	}
	if delta := wheelDelta(wheel.Button); delta != 0 {
		host.detailOffset = max(0, host.detailOffset+delta*3)
	}
	c.painted = nil
	return true
}

func (c *Client) finishDispatch(before *Client, route Route, modal bool, selection chrome.Hint, cmd tea.Cmd) tea.Cmd {
	after := c.visible()
	if c.keysOpen {
		// An asynchronous update may change the route or replace a command
		// while Enter is queued. Keep focus only on the same command.
		if before == after && route == after.workspace.Route() && modal == after.workspace.PointerModal() {
			c.keysSelected = c.shortcutMenu().IndexOf(selection)
		} else {
			c.keysSelected, c.keysOffset = -1, 0
		}
	}
	if c.focused && (before != after || route != after.workspace.Route()) && after.workspace.Route() != Chat {
		c.entrance = anim.NewPresence(anim.Duration(180*time.Millisecond), anim.FPS(24))
		cmd = tea.Batch(cmd, c.entrance.Show())
	}
	return cmd
}

func (c *Client) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	msg, cmd, stop := c.normalizeEvent(msg)
	if stop {
		return c, cmd
	}
	if key, ok := msg.(tea.KeyPressMsg); ok && key.Code == tea.KeyF1 {
		c.keysOpen = !c.keysOpen
		c.keysSelected, c.keysOffset = 0, 0
		return c, nil
	}
	if c.keysOpen {
		if model, menuCmd, handled := c.updateShortcutMenu(msg); handled {
			return model, menuCmd
		}
	}
	host := c.visible()
	if c.handleDetailWheel(host, msg) {
		return c, nil
	}
	click, clicked := msg.(tea.MouseClickMsg)
	clicked = clicked && click.Button == tea.MouseLeft
	link := ""
	if clicked {
		// Before the click scrolls the detail pane back, which moves its links.
		link = chrome.LinkAt(c.contentView().Content, click.X, click.Y, host.workspace.Widths())
	}
	switch msg.(type) {
	case tea.MouseClickMsg, tea.MouseWheelMsg, tea.KeyPressMsg, tea.WindowSizeMsg:
		host.detailOffset = 0
	}
	if clicked {
		if model, clickCmd, handled := c.handleLeftClick(host, click, link); handled {
			return model, clickCmd
		}
	}
	before := c.visible()
	route := before.workspace.Route()
	var selection chrome.Hint
	var modal bool
	if c.keysOpen {
		selection = c.shortcutMenu().Selection()
		modal = before.workspace.PointerModal()
	}
	cmd = c.Dispatch(msg)
	return c, c.finishDispatch(before, route, modal, selection, cmd)
}

func (c *Client) normalizeWindowSize(event tea.WindowSizeMsg) tea.WindowSizeMsg {
	c.side, c.top = 0, 0
	if event.Width >= 40 {
		c.side = 2
	}
	if event.Height >= 16 {
		c.top = 1
	}
	event.Width -= 2 * c.side
	event.Height -= 2 * c.top
	return event
}

func (c *Client) normalizeMouseEvent(event tea.MouseMsg) (tea.Msg, bool) {
	mouse := event.Mouse()
	mouse.X -= c.side
	mouse.Y -= c.top
	switch event.(type) {
	case tea.MouseClickMsg:
		host := c.visible()
		if mouse.X < 0 || mouse.Y < 0 || mouse.X >= host.width || mouse.Y >= host.height {
			return event, true
		}
		return tea.MouseClickMsg(mouse), false
	case tea.MouseReleaseMsg:
		return tea.MouseReleaseMsg(mouse), false
	case tea.MouseMotionMsg:
		return tea.MouseMotionMsg(mouse), false
	case tea.MouseWheelMsg:
		return tea.MouseWheelMsg(mouse), false
	}
	return event, false
}

func (c *Client) normalizeEvent(msg tea.Msg) (tea.Msg, tea.Cmd, bool) {
	switch event := msg.(type) {
	case tea.WindowSizeMsg:
		return c.normalizeWindowSize(event), nil, false
	case tea.MouseMsg:
		normalized, stop := c.normalizeMouseEvent(event)
		return normalized, nil, stop
	case anim.FrameMsg:
		return msg, c.entrance.Update(msg), true
	case tea.FocusMsg:
		c.focused = true
	case tea.BlurMsg:
		c.focused = false
		c.entrance = anim.Presence{}
	}
	return msg, nil, false
}

func (c *Client) updateShortcutMenu(msg tea.Msg) (tea.Model, tea.Cmd, bool) {
	switch v := msg.(type) {
	case tea.KeyPressMsg:
		menu := c.shortcutMenu()
		switch v.String() {
		case "esc":
			c.keysOpen = false
		case "up":
			c.keysSelected = max(0, c.keysSelected-1)
		case "down":
			c.keysSelected++
		case "pgup":
			c.keysSelected = max(0, c.keysSelected-menu.PageSize())
		case "pgdown":
			c.keysSelected += menu.PageSize()
		case "enter":
			model, cmd := c.runShortcut(menu.PrimaryKey(), 0)
			return model, cmd, true
		}
		return c, nil, true
	case tea.MouseClickMsg:
		if v.Button == tea.MouseLeft {
			label, col, dismiss := c.shortcutMenu().Hit(v.X, v.Y)
			if dismiss {
				c.keysOpen = false
			}
			if label != "" {
				model, cmd := c.runShortcut(label, col)
				return model, cmd, true
			}
		}
		return c, nil, true
	case tea.MouseWheelMsg:
		c.shortcutMenu()
		if delta := wheelDelta(v.Button); delta != 0 {
			c.keysSelected = max(0, c.keysSelected+delta*3)
		}
		return c, nil, true
	case tea.MouseMsg, tea.PasteMsg, tea.KeyReleaseMsg:
		return c, nil, true
	}
	return c, nil, false
}

func wheelDelta(button tea.MouseButton) int {
	if button == tea.MouseWheelUp {
		return -1
	}
	if button == tea.MouseWheelDown {
		return 1
	}
	return 0
}

func findRowActionKey(host *Client, action, description string) (tea.KeyPressMsg, bool) {
	if action == "" {
		return tea.KeyPressMsg{}, false
	}
	for _, hint := range host.shortcuts() {
		if hint.Key == action && hint.Does == description {
			if key, ok := shortcutKey(hint.Key, 0); ok {
				return key, true
			}
		}
	}
	return tea.KeyPressMsg{}, false
}

func (c *Client) handleRowPick(host *Client, pick *terminalui.RowTarget) (tea.Model, tea.Cmd) {
	if key, ok := findRowActionKey(host, pick.Action, pick.Description); ok {
		return c.Update(key)
	}
	steps := pick.Steps
	key := tea.KeyDown
	if steps < 0 {
		steps, key = -steps, tea.KeyUp
	}
	var cmds []tea.Cmd
	for range steps {
		cmds = append(cmds, host.Dispatch(tea.KeyPressMsg{Code: key}))
	}
	return c, tea.Batch(cmds...)
}

// handleLeftClick runs what a click lands on: a dialog, a hint, a row, then the
// link under it. Mouse mode sends clicks here, so the terminal does not follow
// a link itself.
func (c *Client) handleLeftClick(host *Client, click tea.MouseClickMsg, link string) (tea.Model, tea.Cmd, bool) {
	if host.workspace.PointerModal() {
		label, col := host.workspace.DialogShortcut(click.X, click.Y)
		if key, ok := shortcutKey(label, col); ok {
			model, cmd := c.Update(key)
			return model, cmd, true
		}
		return c, nil, true
	}
	if click.Y == host.height-1 {
		if key, ok := host.footerKey(click.X); ok {
			model, cmd := c.Update(key)
			return model, cmd, true
		}
		return c, nil, false
	}
	if pick := host.rowPick.Hit(image.Pt(click.X, click.Y)); pick != nil {
		model, cmd := c.handleRowPick(host, pick)
		return model, cmd, true
	}
	if open := host.workspace.OpenLink(link); open != nil {
		return c, open, true
	}
	return c, nil, false
}

func (c *Client) shortcutMenu() chrome.ShortcutMenu {
	host := c.visible()
	menu := chrome.NewShortcutMenu(host.shortcuts(), c.keysSelected, c.keysOffset, host.width, host.height)
	c.keysSelected, c.keysOffset = menu.Cursor()
	return menu
}

func (c *Client) runShortcut(label string, col int) (tea.Model, tea.Cmd) {
	key, ok := shortcutKey(label, col)
	if !ok {
		return c, nil
	}
	c.keysOpen = false
	if key.Code == tea.KeyF1 {
		return c, nil
	}
	return c.Update(key)
}

func (c *Client) View() tea.View {
	view := c.contentView()
	if c.keysOpen {
		host := c.visible()
		view.SetContent(c.shortcutMenu().Render(view.Content, host.width, host.height))
		view.Cursor = nil
	}
	if c.side != 0 {
		pad := strings.Repeat(" ", c.side)
		view.SetContent(pad + strings.ReplaceAll(view.Content, "\n", "\n"+pad))
	}
	if c.top != 0 {
		view.SetContent("\n" + view.Content + "\n")
	}
	if view.Cursor != nil {
		cursor := *view.Cursor
		cursor.X += c.side
		cursor.Y += c.top
		view.Cursor = &cursor
	}
	return view
}

func clipDetailRows(host *Client, detail terminalui.Rows) terminalui.Rows {
	return func(width, height int) []string {
		rows := detail(width, height+host.detailOffset)
		end := len(rows)
		for end > 0 && strings.TrimSpace(ansi.Strip(rows[end-1])) == "" {
			end--
		}
		host.detailOffset = min(host.detailOffset, max(0, end-height))
		return rows[host.detailOffset:min(len(rows), host.detailOffset+height)]
	}
}

func renderScreenBody(host *Client, screen Screen, footer chrome.FooterRenderer) string {
	if screen.Page == nil {
		return screen.Draw(footer)
	}
	page := screen.Page(footer)
	host.rowPick = page.Pick
	page.DetailBounds = &host.detailBounds
	if page.Detail != nil && host.detailOffset > 0 {
		page.Detail = clipDetailRows(host, page.Detail)
	}
	return page.Render(host.width, host.height, host.theme())
}

func renderHostView(host *Client, route Route) tea.View {
	host.footerSpans = nil
	footer := func(width int, hints []chrome.Hint, status string, urgent bool) string {
		line, spans := chrome.LayoutFooter(width, hints, status, urgent)
		if len(hints) > 0 {
			host.footerSpans = spans
		}
		return line
	}
	host.rowPick = nil
	host.detailBounds = image.Rectangle{}
	if host.detailRoute != route {
		host.detailOffset = 0
	}
	host.detailRoute = route
	body := renderScreenBody(host, host.screens[route], footer)
	view := tea.NewView(host.workspace.Overlay(body))
	view.WindowTitle = host.workspace.WindowTitle()
	view.ProgramStatus = host.workspace.ProgramStatus()
	view.ReportFocus = true
	view.AltScreen = true
	view.MouseMode = tea.MouseModeCellMotion
	return view
}

func (c *Client) animateEntrance(view tea.View) tea.View {
	header, body, ok := strings.Cut(view.Content, "\n")
	if !ok {
		return view
	}
	progress := c.entrance.Progress()
	glyph := "·"
	if progress >= 0.45 {
		glyph = "✧"
	}
	header = strings.Replace(header, "✦", glyph, 1)
	// Pulse the existing rule without shifting the title or the filter below.
	offset := 0
	for range int(progress * 12) {
		index := strings.Index(header[offset:], "─")
		if index < 0 {
			break
		}
		offset += index + len("─")
	}
	header = header[:offset] + strings.Replace(header[offset:], "─", "━", 1)
	view.SetContent(header + "\n" + body)
	return view
}

func (c *Client) contentView() tea.View {
	host := c.visible()
	route := host.workspace.Route()
	animated := c.focused && route != Chat && c.entrance.Animating()
	if c.painted == nil || !animated {
		view := renderHostView(host, route)
		if !animated {
			return view
		}
		c.painted = &view
	}
	return c.animateEntrance(*c.painted)
}
