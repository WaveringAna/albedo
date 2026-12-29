// Package transfer manages moving a session to another daemon from the terminal.
package transfer

import (
	"cmp"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/tui/chat/transcript"

	"albedo/cli/internal/tui/screens/pickers/folder"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/attach"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/mesh"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// cdPhase is where the /cd question box is: asking while the preflight is
// out or answered, then moving, attaching or failed once yes was chosen. A
// move that reaches its checklist waits there until it is finished.
type cdPhase int

const (
	cdAsking cdPhase = iota
	cdMoving
	cdChecklist
	cdFinishing
	cdAttaching
	cdFailed
)

// The one question a /cd to another host's folder asks, worded as ana
// decided it.
const (
	cdQuestionText = "Copy memory and move the agent to this machine's daemon?"
	cdQuestionNote = "No runs only the model's python kernel remotely while its agent loop stays on this machine."
)

// Question is the box /cd opens over the screen for a folder on another
// host: yes moves the whole session to that host's daemon, no moves only
// its kernel there, as /cd always did. A session the target can only run on
// another of its profiles lists them under yes, to pick one. ↑↓ moves
// between the lines, enter does the highlighted one, esc changes nothing.
type Question struct {
	retry     *folder.Retry
	preflight *daemon.TransferPreflight
	// profiles is the target profile picked for each session that can't
	// run there on its own, sent with the move.
	profiles   map[string]string
	sessionID  string
	target     string
	name       string // the host as typed, or as a reopened move names it
	transferID string
	// failure is why the move failed, or why the preflight could not say.
	failure    string
	move       daemon.Move
	mouseHints []chrome.Hint
	gen        int64
	frame      int
	phase      cdPhase
	// option, from 1, is a highlighted line of pickOptions; at 0 yes is the
	// highlight, or no. touched says a key moved it before the preflight
	// answered, so the answer leaves it where it is.
	option       int
	yes, touched bool
	// hidden is a box put away with esc while the daemon goes on moving.
	hidden bool
	// later is the checklist's highlight on its second line.
	later bool
	// listed is a box on a move that reached its checklist, or reopened on
	// one: it shows the checklist, and a retry reads the move again rather
	// than starting it.
	listed bool
}

func newCDQuestion(sessionID, target string, retry *folder.Retry) *Question {
	return &Question{sessionID: sessionID, target: target, name: typedHost(target), retry: retry, gen: int64(screenstate.NextGeneration())}
}

// acceptPreflight applies only the answer to this question's request.
func (q *Question) acceptPreflight(msg cdPreflightMsg) {
	if msg.Gen != q.gen {
		return
	}
	if msg.Err != nil {
		msg.Err = fmt.Errorf("could not check %s: %w", q.host(), msg.Err)
	}
	q.target = cmp.Or(msg.Target, q.target)
	q.checked(msg.Preflight, msg.Err)
}

func (q *Question) advanceFrame(gen int64) bool {
	if gen != q.gen || !q.checking() && q.phase != cdMoving && q.phase != cdFinishing && q.phase != cdAttaching {
		return false
	}
	q.frame++
	return true
}

func (q *Question) accepts(gen int64, phase cdPhase) bool {
	return gen == q.gen && q.phase == phase
}

func newChecklistQuestion(sessionID string, pending *daemon.SessionMovePending) *Question {
	q := newCDQuestion(sessionID, "", nil)
	q.preflight = &daemon.TransferPreflight{TargetDaemon: protocol.TransferTargetDaemon{Host: pending.Host}}
	q.name, q.transferID, q.phase, q.listed = pending.Host, pending.TransferID, cdMoving, true
	return q
}

func (q *Question) startFinishing() {
	q.phase, q.failure = cdFinishing, ""
}

func (q *Question) finishResult(err error) bool {
	if err != nil {
		q.phase, q.hidden, q.failure = cdChecklist, false, "could not finish the move: "+err.Error()
		return false
	}
	q.phase = cdMoving
	return true
}

// host is the target's host as the session's place shows it. A paired machine
// answers with its full ID, so the name typed for it stands in.
func (q *Question) host() string {
	host := q.name
	if q.preflight != nil && !mesh.ValidID(q.preflight.TargetDaemon.Host) {
		host = cmp.Or(q.preflight.TargetDaemon.Host, host)
	}
	if mesh.ValidID(host) {
		return attach.ShortID(host)
	}
	return host
}

// place is the target as the box shows it. A move pins a paired machine's
// address, which reads as its name and folder.
func (q *Question) place() string {
	if uri, ok := strings.CutPrefix(q.target, "iroh://"); ok {
		_, path, _ := strings.Cut(uri, "/")
		return q.host() + ":/" + path
	}
	return q.target
}

// typedHost is the host a target was typed with.
func typedHost(target string) string {
	if uri, ok := strings.CutPrefix(target, "iroh://"); ok {
		host, _, _ := strings.Cut(uri, "/")
		return host
	}
	host, _ := daemon.SplitLocation(target)
	return host
}

func (q *Question) checking() bool { return q.preflight == nil && q.failure == "" }

// canMove says yes is a choice: the target's daemon answered and can take it.
func (q *Question) canMove() bool { return q.preflight != nil && q.preflight.Available }

// unavailable is why yes can't be chosen, and the daemon's own words under
// it when why is a reading of them.
func (q *Question) unavailable() (why, words string) {
	reason := q.failure
	if q.preflight != nil {
		reason = chrome.Text(q.preflight.Reason)
	}
	if reason == "" {
		return "no albedo daemon answered on " + q.host(), ""
	}
	if q.preflight != nil {
		if read := cdRefusal(chrome.Text(q.preflight.Code), q.host()); read != "" {
			return read, reason
		}
	}
	return reason, ""
}

// failed is why the move failed, and the daemon's own words under it when
// why is a reading of them.
func (q *Question) failed() (why, words string) {
	if refusal := q.refusal(); q.move.State == "failed" {
		if read := cdRefusal(refusal.Code, q.host()); read != "" {
			return read, refusal.Detail
		}
	}
	return q.failure, ""
}

// refusal is why the daemon says the move went wrong, empty when it did not.
func (q *Question) refusal() protocol.SafeReason {
	if q.move.Error == nil {
		return protocol.SafeReason{}
	}
	return *q.move.Error
}

// cdRefusal reads a target's refusal of what this daemon sends for a
// person, or is empty for other codes, whose detail says it already.
func cdRefusal(code, host string) string {
	switch code {
	case daemon.TransferTargetOlder:
		return "The target daemon is older than this one and can't accept this session. Update albedo on " + host + "."
	case daemon.TransferUnsupported:
		return "The daemon on " + host + " can't carry this session's data. It may be older than this one, or one of its extensions failed to load there."
	case daemon.TransferExtensionUnavailable:
		return "An extension this session uses isn't available on " + host + ": it failed to load there."
	}
	return ""
}

// checked takes the preflight's answer. The highlight goes to yes when the
// move is possible, unless a key already moved it.
func (q *Question) checked(preflight daemon.TransferPreflight, err error) {
	if err != nil {
		q.failure = err.Error()
		q.yes = false
		return
	}
	q.preflight = &preflight
	q.yes = preflight.Available && (q.yes || !q.touched)
	q.option = 0
	q.profiles = nil
	for _, r := range q.picks() {
		if q.profiles == nil {
			q.profiles = map[string]string{}
		}
		q.profiles[r.SessionID] = r.Alternatives[0]
	}
}

// start resumes a listed move or prepares a new transfer, preserving the ID
// for a request whose outcome was uncertain.
func (q *Question) start() (bool, error) {
	if q.listed && q.move.State != "failed" {
		q.phase, q.failure = cdMoving, ""
		return true, nil
	}
	if q.transferID == "" || q.move.State == "failed" {
		id, err := daemon.NewID()
		if err != nil {
			q.phase, q.failure = cdFailed, err.Error()
			return false, err
		}
		q.transferID, q.move = id, daemon.Move{}
	}
	q.phase, q.failure = cdMoving, ""
	return false, nil
}

// progressed applies the latest transfer result before the workspace acts on it.
func (q *Question) progressed(move daemon.Move, err error) {
	if err != nil {
		q.phase, q.hidden, q.failure = cdFailed, false, "could not move this session: "+err.Error()
		if q.listed {
			q.failure = "could not read the move to " + q.host() + ": " + err.Error()
		}
		return
	}
	q.move, q.target = move, cmp.Or(move.Target, q.target)
	switch move.State {
	case "checklist":
		q.phase, q.hidden, q.listed = cdChecklist, false, true
	case "failed":
		q.phase, q.hidden = cdFailed, false
		q.failure = cmp.Or(q.refusal().Detail, q.refusal().Code, "the move failed")
	case "active":
		q.phase = cdAttaching
	}
}

// picks are the moving sessions that run on the target only on another of
// its profiles, each to pick one for.
func (q *Question) picks() []daemon.RunsThere {
	if !q.canMove() {
		return nil
	}
	var picks []daemon.RunsThere
	for _, r := range q.preflight.RunsThere {
		if !r.Ok && len(r.Alternatives) > 0 {
			picks = append(picks, r)
		}
	}
	return picks
}

// cdOption is one profile line under yes: session runs there on profile.
type cdOption struct{ session, profile string }

// pickOptions are the lines of every pick, in the order the box shows them.
func (q *Question) pickOptions() []cdOption {
	var options []cdOption
	for _, r := range q.picks() {
		for _, profile := range r.Alternatives {
			options = append(options, cdOption{r.SessionID, profile})
		}
	}
	return options
}

// step moves the highlight by delta through yes, the profile lines and no,
// wrapping round. It stays on no while yes is unavailable.
func (q *Question) step(delta int) {
	if !q.canMove() {
		return
	}
	n := len(q.pickOptions()) + 2
	at := n - 1 // no
	switch {
	case q.option > 0:
		at = q.option
	case q.yes:
		at = 0
	}
	at = (at + delta + n) % n
	q.yes, q.option = at == 0, 0
	if at > 0 && at < n-1 {
		q.option = at
	}
}

// cdChoice is what a key on the box asks for.
type cdChoice int

const (
	cdNothing cdChoice = iota
	cdClose
	cdHide
	cdChooseYes
	cdChooseNo
	cdFinish
	cdLater
)

// input claims input while the box is visible and applies its hide action.
func (q *Question) input(msg tea.Msg) (cdChoice, bool) {
	if q.hidden {
		return cdNothing, false
	}
	var choice cdChoice
	switch msg := msg.(type) {
	case tea.KeyPressMsg:
		choice = q.key(msg)
	case tea.MouseWheelMsg:
		if msg.Button == tea.MouseWheelUp {
			choice = q.key(tea.KeyPressMsg{Code: tea.KeyUp})
		}
		if msg.Button == tea.MouseWheelDown {
			choice = q.key(tea.KeyPressMsg{Code: tea.KeyDown})
		}
	case tea.MouseMsg, tea.PasteMsg:
	default:
		return cdNothing, false
	}
	if choice == cdHide {
		q.hidden = true
	}
	return choice, true
}

// HiddenStatus is displayed in chat while the question is put away.
func (q *Question) HiddenStatus() string {
	if q == nil || !q.hidden {
		return ""
	}
	return q.statusText()
}

// key settles a key press on a visible box. Every key is the box's: the
// ones it does not use are ignored, like a confirm.
func (q *Question) key(msg tea.KeyPressMsg) cdChoice {
	switch q.phase {
	case cdChecklist:
		return q.checklistKey(msg)
	case cdMoving, cdFinishing, cdAttaching:
		if msg.String() == "esc" {
			return cdHide
		}
		return cdNothing
	case cdFailed:
		switch msg.String() {
		case "enter":
			return cdChooseYes
		case "esc", "ctrl+c":
			return cdClose
		}
		return cdNothing
	case cdAsking:
	}
	switch msg.String() {
	case "down", "ctrl+n", "tab":
		q.touched = true
		q.step(1)
	case "up", "ctrl+p", "shift+tab":
		q.touched = true
		q.step(-1)
	case "enter":
		if q.option > 0 {
			o := q.pickOptions()[q.option-1]
			q.profiles[o.session] = o.profile
			return cdNothing
		}
		if q.yes && q.canMove() {
			return cdChooseYes
		}
		return cdChooseNo
	case "esc", "ctrl+c":
		return cdClose
	}
	return cdNothing
}

// cdTightest is the most a box gives up to fit a short screen.
const cdTightest = 3

// View draws the box, width columns wide and height rows tall at most: a box
// that does not fit drops the note, then the gaps between picks, then the
// facts past their first line and its outer gaps.
func (q *Question) View(width, height int) []string {
	if q.listed {
		return q.checklistView(width, height)
	}
	for tight := 0; ; tight++ {
		if box := q.draw(width, height, tight); len(box) <= height || tight == cdTightest {
			return box
		}
	}
}

// draw is the box with tight steps of view's dropped.
func (q *Question) draw(width, height, tight int) []string {
	outer := widgets.DialogWidth(width)
	inner := outer - 6 // a border and two spaces each side
	var body []string
	wrap := func(style func(string) string, text string) {
		for line := range strings.SplitSeq(ansi.Wrap(transcript.PlainText(text), inner, " "), "\n") {
			body = append(body, style(line))
		}
	}
	plain := func(s string) string { return s }
	faint := func(s string) string { return chrome.DefaultStyles.Faint.Render(s) }
	host := chrome.SingleLine(q.host())
	face := chrome.ConnectingFace(host, q.frame)

	if tight < cdTightest {
		body = append(body, "")
	}
	wrap(func(s string) string { return chrome.DefaultStyles.Muted.Render(s) }, q.place())
	wrap(plain, cdQuestionText)
	if tight < 1 {
		wrap(faint, cdQuestionNote)
	}
	body = append(body, "")
	head := len(body)
	var keys []chrome.Hint
	switch q.phase {
	case cdAsking:
		body = append(body, q.choices(inner, tight)...)
		verb := "cd"
		switch {
		case q.option > 0:
			verb = "pick"
		case q.yes:
			verb = "move"
		}
		keys = []chrome.Hint{{Key: "enter", Does: verb}, {Key: "esc", Does: "cancel"}}
	case cdMoving:
		body = append(body, chrome.DefaultStyles.Muted.Render("moving to "+host)+" "+chrome.DefaultStyles.Agent.Render(face))
		wrap(faint, q.progress())
		keys = []chrome.Hint{{Key: "esc", Does: "hide · the move goes on"}}
	case cdAttaching:
		body = append(body, chrome.DefaultStyles.Success.Render("moved")+chrome.DefaultStyles.Muted.Render(" · opening it on "+host)+" "+chrome.DefaultStyles.Agent.Render(face))
		keys = []chrome.Hint{{Key: "esc", Does: "hide"}}
	case cdFailed:
		why, words := q.failed()
		wrap(func(s string) string { return chrome.DefaultStyles.Error.Render(s) }, why)
		wrap(faint, "the session stays here, as it was.")
		if words != "" {
			body = append(body, "")
			wrap(faint, words)
		}
		keys = []chrome.Hint{{Key: "enter", Does: "retry"}, {Key: "esc", Does: "close"}}
	case cdChecklist, cdFinishing:
	}
	body = append(body, "")
	q.mouseHints = keys
	hints := cdKeys(keys)
	body = append(body, strings.Repeat(" ", max(0, inner-ansi.StringWidth(hints)))+hints)
	if tight < cdTightest {
		body = append(body, "")
	}
	if tight == cdTightest {
		return fitCDFrame(body[:head], body[head:], outer, height)
	}
	return widgets.DialogFrame("/cd", body, outer)
}

// choices are the yes and no lines, the highlighted one marked, each with
// the facts that decide it under it, as tight as view asks.
func (q *Question) choices(inner, tight int) []string {
	host := chrome.SingleLine(q.host())
	var rows []string
	line := func(selected bool, label, aside string) string {
		switch {
		case selected:
			return chrome.DefaultStyles.Prompt.Render("› " + label)
		case aside != "":
			return chrome.DefaultStyles.Faint.Render("  "+label) + "   " + aside
		}
		return chrome.DefaultStyles.Muted.Render("  " + label)
	}
	detail := func(text string) {
		for l := range strings.SplitSeq(ansi.Wrap(transcript.PlainText(text), inner-4, " "), "\n") {
			rows = append(rows, "    "+chrome.DefaultStyles.Faint.Render(l))
		}
	}
	switch {
	case q.checking():
		rows = append(rows, line(false, "yes", chrome.DefaultStyles.Faint.Render("checking "+host+" ")+chrome.DefaultStyles.Agent.Render(chrome.ConnectingFace(host, q.frame))))
	case !q.canMove():
		rows = append(rows, line(false, "yes", chrome.DefaultStyles.Muted.Render("unavailable")))
		why, words := q.unavailable()
		if words == "" {
			detail(why)
			break
		}
		for l := range strings.SplitSeq(ansi.Wrap(transcript.PlainText(why), inner-4, " "), "\n") {
			rows = append(rows, "    "+chrome.DefaultStyles.Muted.Render(l))
		}
		detail(words)
	default:
		rows = append(rows, line(q.yes, "yes", ""))
		if tight < cdTightest {
			detail(q.facts())
		} else {
			rows = append(rows, "    "+chrome.DefaultStyles.Faint.Render(ansi.Truncate(chrome.SingleLine(q.facts()), inner-4, "…")))
		}
		if note := q.waiting(); note != "" {
			for l := range strings.SplitSeq(ansi.Wrap(transcript.PlainText(note), inner-4, " "), "\n") {
				rows = append(rows, "    "+chrome.DefaultStyles.Muted.Render(l))
			}
		}
		rows = append(rows, q.pickRows(inner, tight >= 2)...)
	}
	rows = append(rows, line(!q.yes && q.option == 0, "no", ""))
	return rows
}

// pickRows are, for each session that needs a pick, why it can't run on
// its own profile there and the target's profiles it can run on, the
// picked one filled in; gapless leaves out the blank lines around each.
func (q *Question) pickRows(inner int, gapless bool) []string {
	var rows []string
	n := 0
	for _, r := range q.picks() {
		if !gapless {
			rows = append(rows, "")
		}
		rows = append(rows, "    "+chrome.DefaultStyles.Muted.Render(chrome.SingleLine(r.Name)+" · "+chrome.SingleLine(r.Model)))
		for l := range strings.SplitSeq(ansi.Wrap(transcript.PlainText(chrome.Text(r.Reason))+"; run it there on", inner-4, " "), "\n") {
			rows = append(rows, "    "+chrome.DefaultStyles.Faint.Render(l))
		}
		for _, profile := range r.Alternatives {
			n++
			mark := "○ "
			if q.profiles[r.SessionID] == profile {
				mark = "● "
			}
			label := chrome.SingleLine(profile)
			switch {
			case q.option == n:
				rows = append(rows, "    "+chrome.DefaultStyles.Prompt.Render("› "+mark+label))
			case mark == "● ":
				rows = append(rows, "    "+chrome.DefaultStyles.Muted.Render("  "+mark+label))
			default:
				rows = append(rows, "    "+chrome.DefaultStyles.Faint.Render("  "+mark+label))
			}
		}
	}
	if len(rows) > 0 && !gapless {
		rows = append(rows, "")
	}
	return rows
}

// waiting says why moving sessions the target can't run yet have to wait
// there, or "" when none do. A session with alternatives is a pick instead.
func (q *Question) waiting() string {
	var reasons []string
	for _, r := range q.preflight.RunsThere {
		if reason := chrome.Text(r.Reason); !r.Ok && len(r.Alternatives) == 0 && !slices.Contains(reasons, reason) {
			reasons = append(reasons, reason)
		}
	}
	if len(reasons) == 0 {
		return ""
	}
	return strings.Join(reasons, "; ") + ". Sign in there or choose another model with /model after the move."
}

// facts say what yes moves: the sessions and where it lands.
func (q *Question) facts() string {
	p := q.preflight
	text := widgets.Counted(max(1, len(p.Sessions)), "session") + " with memory and work items move to " + q.host() + "'s daemon"
	if home := chrome.Text(p.TargetDaemon.Home); home != "" {
		text += " (" + home + ")"
	}
	return text + "; this machine keeps a read-only record."
}

func (q *Question) progress() string {
	m := q.move
	state := m.State
	switch state {
	case "", "checking":
		state = "checking"
	case "copying":
		if m.Progress.BytesTotal > 0 {
			state = fmt.Sprintf("copying %s of %s", sizeText(m.Progress.BytesDone), sizeText(m.Progress.BytesTotal))
		}
	}
	if reason := chrome.Text(m.Reason); reason != "" {
		state += " · " + reason
	}
	return state
}

// statusText is the move as one line, for the status line under a hidden
// box.
func (q *Question) statusText() string {
	switch q.phase {
	case cdMoving:
		return "moving to " + q.host() + " · " + q.progress()
	case cdFinishing:
		return "finishing the move to " + q.host()
	case cdAttaching:
		return "moved · opening it on " + q.host()
	case cdAsking, cdChecklist, cdFailed:
		return ""
	}
	return ""
}

func cdKeys(keys []chrome.Hint) string {
	return chrome.KeyHints(keys...)
}

// Keep the destination and question fixed. When choices overflow, move
// their window with the keyboard focus and keep the action hints below it.
func fitCDFrame(head, body []string, width, height int) []string {
	if len(head)+len(body)+2 <= height {
		return widgets.DialogFrame("/cd", append(head, body...), width)
	}
	compact := func(rows []string) []string {
		return slices.DeleteFunc(rows, func(s string) bool { return strings.TrimSpace(s) == "" })
	}
	head, body = compact(head), compact(body)
	room := height - 2 - len(head)
	if len(body) > room && room >= 2 {
		choices, keys := body[:len(body)-1], body[len(body)-1]
		selected := slices.IndexFunc(choices, func(s string) bool {
			return strings.HasPrefix(strings.TrimSpace(ansi.Strip(s)), "›")
		})
		start := widgets.WindowStart(len(choices), selected, room-1)
		body = slices.Concat(choices[start:start+room-1], []string{keys})
	}
	return widgets.DialogFrame("/cd", append(head, body...), width)
}

// sizeText is a byte count as a person reads it.
func sizeText(n int64) string {
	const unit = 1024
	if n < unit {
		return fmt.Sprintf("%d B", n)
	}
	value, suffix := float64(n)/unit, "KiB"
	for _, next := range []string{"MiB", "GiB", "TiB"} {
		if value < unit {
			break
		}
		value, suffix = value/unit, next
	}
	return fmt.Sprintf("%.1f %s", value, suffix)
}

// Visible reports whether the question currently owns keyboard and pointer input.
func (q *Question) Visible() bool { return q != nil && !q.hidden }

func (q *Question) Dialog(width, height int) ([]string, []chrome.Hint) {
	rows := q.View(width, height)
	return rows, q.mouseHints
}
