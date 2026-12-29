package quota

import (
	"fmt"
	"math"
	"strings"
	"time"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/terminalclient/chrome"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

// A reading older than this was not polled on schedule: the daemon polls at
// least every ten minutes, and a failing account backs off to an hour.
const quotaStale = 30 * time.Minute

const (
	quotaBarSlots     = 10
	quotaTextTagWidth = 22
	// Warm from here, red from quotaHot. The daemon polls busier from the same 80.
	quotaWarm = 80.0
	quotaHot  = 95.0
	// The pane's trail shows at least a day, so a short window's resets show.
	quotaTrailMin = 24 * time.Hour
	quotaTrailMax = 7 * 24 * time.Hour
)

// quotaPoint is one reading of a limit's percent.
type quotaPoint struct {
	At      time.Time
	Percent float64
}

type quotaStanding int

const (
	quotaFresh   quotaStanding = iota
	quotaOld                   // polled long ago, or past its own reset
	quotaFailed                // the provider reported an error
	quotaText                  // answered with a count in words, not a percentage
	quotaTextOld               // a text reading polled long ago, or past its reset
	quotaUnknown               // answered without a percentage or a count
)

func quotaKey(r daemon.QuotaObservation) string {
	return r.Provider + "/" + r.AccountID + "/" + r.LimitID
}

func quotaSection(r daemon.QuotaObservation) string {
	if r.AccountID == r.Provider {
		return r.Provider
	}
	return r.Provider + " · " + r.AccountID
}

// quotaName is what a row is called. A poll that failed with no limits has no
// label of its own: its section already names the account, so the row says
// what happened.
func quotaName(r daemon.QuotaObservation) string {
	switch {
	case r.Label != "":
		return r.Label
	case r.Error != nil:
		return "last check failed"
	case r.LimitID != "":
		return r.LimitID
	}
	return "no limits reported"
}

// quotaWindow is a limit's window as a noun phrase: the provider's labels read
// "5h window" or "7 days", and the pane says "the <window> window".
func quotaWindow(r daemon.QuotaObservation) string {
	if r.WindowLabel == nil {
		return ""
	}
	return strings.TrimSpace(strings.TrimSuffix(*r.WindowLabel, " window"))
}

// quotaDesc is a limit's window, unless its label already says it.
func quotaDesc(r daemon.QuotaObservation) string {
	if r.WindowLabel == nil || *r.WindowLabel == r.Label {
		return ""
	}
	return *r.WindowLabel
}

func parseStamp(s string) (time.Time, bool) {
	t, err := time.Parse(time.RFC3339, s)
	return t, err == nil
}

func resetOf(r daemon.QuotaObservation) (time.Time, bool) {
	if r.ResetsAt == nil {
		return time.Time{}, false
	}
	return parseStamp(*r.ResetsAt)
}

// usedOf is what a reading says it used: the percent, or the provider's
// count in words (credits drawn against a pool with no allowance to
// divide by). One of them is absent; neither means the reading says
// nothing about use.
func usedOf(r daemon.QuotaObservation) (percent float64, text string, known bool) {
	switch {
	case r.UsedPercent != nil:
		return *r.UsedPercent, "", true
	case r.UsedText != nil && *r.UsedText != "":
		return 0, *r.UsedText, true
	}
	return 0, "", false
}

func standingOf(r daemon.QuotaObservation, at time.Time) quotaStanding {
	seen, _ := parseStamp(r.ObservedAt)
	resets, hasReset := resetOf(r)
	_, _, known := usedOf(r)
	switch {
	case r.Error != nil:
		return quotaFailed
	case !known:
		return quotaUnknown
	}
	stale := at.Sub(seen) > quotaStale || (hasReset && !resets.After(at))
	if r.UsedPercent == nil {
		if stale {
			return quotaTextOld
		}
		return quotaText
	}
	if stale {
		return quotaOld
	}
	return quotaFresh
}

// span writes a duration as 40m, 2h14m or 3d4h: two units at most.
// quotaInk is the color a percent is drawn in: the brand ramp until it runs
// warm, then yellow, then red.
func quotaInk(percent, t float64) lipgloss.Style {
	switch {
	case percent >= quotaHot:
		return chrome.DefaultStyles.Error
	case percent >= quotaWarm:
		return chrome.DefaultStyles.Warning
	}
	return chrome.BrandInk(t)
}

// quotaBar fills slots toward percent. A reading that is not current keeps
// its fill in the faintest ink, so it cannot pass for one.
func quotaBar(percent float64, current bool) string {
	filled := int(math.Round(percent / 100 * quotaBarSlots))
	if percent > 0 {
		filled = max(filled, 1)
	}
	var b strings.Builder
	for i := range quotaBarSlots {
		switch {
		case i >= filled:
			b.WriteString(chrome.DefaultStyles.Decor.Render("▱"))
		case !current:
			b.WriteString(chrome.DefaultStyles.Faint.Render("▰"))
		default:
			b.WriteString(quotaInk(percent, float64(i)/(quotaBarSlots-1)).Render("▰"))
		}
	}
	return b.String()
}

// quotaTag is the right edge of a row: the bar, the percent and when it
// resets, or why there is no bar.
func quotaTag(r daemon.QuotaObservation, at time.Time) string {
	standing := standingOf(r, at)
	if standing == quotaFailed {
		return chrome.DefaultStyles.Error.Render("no reading")
	}
	if standing == quotaUnknown {
		return chrome.DefaultStyles.Faint.Render("no percentage")
	}
	percent, text, _ := usedOf(r)
	note := chrome.DefaultStyles.Faint.Render(chrome.Cell(quotaTagNote(r, standing, at), 9, true))
	if text != "" {
		text = ansi.Truncate(text, quotaTextTagWidth, "…")
		return chrome.DefaultStyles.Faint.Render(text) + "  " + note
	}
	percentText := fmt.Sprintf("%3.0f%%", percent)
	if standing == quotaOld {
		percentText = chrome.DefaultStyles.Faint.Render(percentText)
	}
	return quotaBar(percent, standing == quotaFresh) + " " + percentText + "  " + note
}

// quotaTagNote is the small right-edge note: when a fresh reading resets,
// or how long ago a stale one was seen.
func quotaTagNote(r daemon.QuotaObservation, standing quotaStanding, at time.Time) string {
	if standing == quotaOld || standing == quotaTextOld {
		seen, _ := parseStamp(r.ObservedAt)
		return "seen " + widgets.DurationSpan(at.Sub(seen))
	}
	if resets, ok := resetOf(r); ok {
		return "in " + widgets.DurationSpan(resets.Sub(at))
	}
	return ""
}

// summary is the highlighted limit on one line, for a terminal with no room
// for the pane.
func (m *Model) summary(r daemon.QuotaObservation) string {
	var parts []string
	switch standingOf(r, m.at) {
	case quotaFailed:
		parts = append(parts, "last check failed")
	case quotaUnknown:
		parts = append(parts, "no percentage reported")
	case quotaText, quotaTextOld:
		_, text, _ := usedOf(r)
		parts = append(parts, text)
		if resets, ok := resetOf(r); ok && resets.After(m.at) {
			parts = append(parts, "resets in "+widgets.DurationSpan(resets.Sub(m.at)))
		}
	case quotaFresh, quotaOld:
		parts = append(parts, fmt.Sprintf("%.0f%% used", *r.UsedPercent))
		if resets, ok := resetOf(r); ok && resets.After(m.at) {
			parts = append(parts, "resets in "+widgets.DurationSpan(resets.Sub(m.at)))
		}
	}
	return chrome.DefaultStyles.Faint.Render(strings.Join(parts, " · "))
}

// details is the pane: what the reading says, then the limit's recent past.
func (m *Model) details(r daemon.QuotaObservation, width int) []string {
	subtitle := r.Provider + " · " + r.AccountID
	if r.Plan != nil {
		subtitle += " · " + *r.Plan
	}
	lines := widgets.PaneTitle(quotaName(r), subtitle, width)
	facts := m.detailsFacts(r, width)
	switch standingOf(r, m.at) {
	case quotaFailed, quotaUnknown:
		return append(lines, facts...)
	case quotaText, quotaTextOld:
		lines = append(lines, m.textTrail(r, width)...)
	case quotaFresh, quotaOld:
		lines = append(lines, m.detailsTrail(r, width)...)
	}
	return append(append(lines, ""), facts...)
}

func (m *Model) detailsFacts(r daemon.QuotaObservation, width int) []string {
	seen, _ := parseStamp(r.ObservedAt)
	var facts []string
	if r.UsedPercent != nil {
		used := fmt.Sprintf("%.0f%%", *r.UsedPercent)
		if window := quotaWindow(r); window != "" {
			used += " of the " + window + " window"
		}
		facts = append(facts, widgets.FactRows("used", used, width)...)
	} else if _, text, known := usedOf(r); known {
		facts = append(facts, widgets.FactRows("used", text, width)...)
	}
	if resets, ok := resetOf(r); ok {
		when := resets.In(m.at.Location()).Format("15:04")
		if resets.Sub(m.at) >= 24*time.Hour {
			when = resets.In(m.at.Location()).Format("Mon 15:04")
		}
		text := "already reset"
		if resets.After(m.at) {
			text = "in " + widgets.DurationSpan(resets.Sub(m.at)) + " · " + when
		}
		facts = append(facts, widgets.FactRows("resets", text, width)...)
	}
	facts = append(facts, widgets.FactRows("seen", widgets.DurationSpan(m.at.Sub(seen))+" ago", width)...)
	if r.Scope != nil {
		facts = append(facts, widgets.FactRows("scope", *r.Scope, width)...)
	}
	if r.Error != nil {
		facts = append(facts, widgets.FactRows("error", r.Error.Detail, width)...)
	}
	return facts
}

func (m *Model) detailsTrail(r daemon.QuotaObservation, width int) []string {
	trail, asked := m.trails[quotaKey(r)]
	switch {
	case !asked || trail.pending:
		return []string{chrome.DefaultStyles.Faint.Render("reading history…")}
	case trail.failed:
		return []string{chrome.DefaultStyles.Faint.Render("history unavailable")}
	case len(trail.points) < 2:
		return []string{chrome.DefaultStyles.Faint.Render("not enough readings yet")}
	default:
		from := quotaTrailFrom(trail.points, m.trailSince(r))
		reach := quotaReach(m.at.Sub(from))
		var lines []string
		if pace := quotaPace(trail.points, r, m.at); pace != "" {
			lines = append(lines, widgets.FactRows("pace", pace, width)...)
		}
		lines = append(lines, chrome.DefaultStyles.Muted.Render("last "+reach))
		lines = append(lines, quotaSpark(trail.points, from, m.at, width)...)
		lines = append(lines, quotaAxis(reach+" ago", "now", width))
		return lines
	}
}

// textTrail is a text limit's recent past: the counts it reported, oldest
// first. There is no percent to pace, so the pane lists them plainly.
func (m *Model) textTrail(r daemon.QuotaObservation, width int) []string {
	trail, asked := m.trails[quotaKey(r)]
	switch {
	case !asked || trail.pending:
		return []string{chrome.DefaultStyles.Faint.Render("reading history…")}
	case trail.failed:
		return []string{chrome.DefaultStyles.Faint.Render("history unavailable")}
	case len(trail.counts) < 2:
		return []string{chrome.DefaultStyles.Faint.Render("not enough readings yet")}
	}
	from := m.trailSince(r)
	if trail.counts[0].At.Sub(from) > quotaStale {
		from = trail.counts[0].At
	}
	reach := quotaReach(m.at.Sub(from))
	heading := "last " + reach
	spanDays := m.at.Sub(from) >= 24*time.Hour
	counts := trail.counts
	if len(counts) > quotaTextTrailRows {
		counts = counts[len(counts)-quotaTextTrailRows:]
		heading = fmt.Sprintf("last %d readings", len(counts))
	}
	lines := []string{chrome.DefaultStyles.Muted.Render(heading)}
	for _, c := range counts {
		when := c.At.In(m.at.Location()).Format("15:04")
		if spanDays {
			when = c.At.In(m.at.Location()).Format("Mon 15:04")
		}
		lines = append(lines, widgets.FactRows(when, c.Text, width)...)
	}
	return lines
}

// quotaTextTrailRows caps the listed counts: a busy text limit can report
// hundreds of readings in its trail window, and the pane lists, not draws.
const quotaTextTrailRows = 12

// quotaTrailSpan is how far back a limit's trail reaches: its window, but
// never so little that a short window shows no reset.
func quotaTrailSpan(r daemon.QuotaObservation) time.Duration {
	span := quotaTrailMin
	if r.WindowSeconds != nil {
		span = time.Duration(*r.WindowSeconds) * time.Second
	}
	return min(max(span, quotaTrailMin), quotaTrailMax)
}

// quotaTrailFrom is where a trail's picture starts: the bound it was asked for,
// or the first reading when the daemon had fewer than that to give (a busy
// limit fills the client's row cap before it reaches back as far). A first
// reading within a poll of the bound still counts as reaching it, so an
// ordinary trail keeps its round label.
func quotaTrailFrom(points []quotaPoint, since time.Time) time.Time {
	if len(points) > 0 && points[0].At.Sub(since) > quotaStale {
		return points[0].At
	}
	return since
}

// quotaReach names a trail's span in whole hours up to two days, where a
// day count would read as a different scale. Under an hour it keeps the
// minutes, so a short trail does not claim to reach nowhere.
func quotaReach(span time.Duration) string {
	if span < time.Hour {
		return widgets.DurationSpan(span)
	}
	if span <= 48*time.Hour {
		return fmt.Sprintf("%dh", span/time.Hour)
	}
	return widgets.DurationSpan(span)
}

func quotaAxis(left, right string, width int) string {
	gap := max(1, width-ansi.StringWidth(left)-ansi.StringWidth(right))
	return chrome.DefaultStyles.Faint.Render(left + strings.Repeat(" ", gap) + right)
}

// quotaSpark draws the points between from and to as two rows of bars, so a
// column has sixteen levels. A column holds the last reading at or before its
// end, blank before the first reading and once the last one is stale: a
// limit that stopped being polled shows the gap.
func quotaSpark(points []quotaPoint, from, to time.Time, width int) []string {
	bars := []rune("▁▂▃▄▅▆▇█")
	step := to.Sub(from) / time.Duration(width)
	top, bottom := make([]string, width), make([]string, width)
	next, last, lastAt, seen := 0, 0.0, time.Time{}, false
	for col := range width {
		end := from.Add(step * time.Duration(col+1))
		for next < len(points) && !points[next].At.After(end) {
			last, lastAt, seen = points[next].Percent, points[next].At, true
			next++
		}
		top[col], bottom[col] = " ", " "
		if !seen || end.Sub(lastAt) > quotaStale {
			continue
		}
		level := int(math.Round(last / 100 * 16))
		if last > 0 {
			level = max(level, 1)
		}
		ink := quotaInk(last, last/100)
		switch {
		case level == 0:
			bottom[col] = chrome.DefaultStyles.Decor.Render("▁")
		case level > 8:
			bottom[col], top[col] = ink.Render("█"), ink.Render(string(bars[level-9]))
		default:
			bottom[col] = ink.Render(string(bars[level-1]))
		}
	}
	return []string{strings.Join(top, ""), strings.Join(bottom, "")}
}

// quotaPace says where the limit is heading, from how fast the current
// window filled over the last hour and a half. It says nothing when there is
// too little since the window began to tell.
func quotaPace(points []quotaPoint, r daemon.QuotaObservation, at time.Time) string {
	const lookback, enough, still = 90 * time.Minute, 20 * time.Minute, 0.5 // percent an hour
	var recent []quotaPoint
	for _, p := range points {
		switch {
		case at.Sub(p.At) > lookback:
		case len(recent) > 0 && p.Percent < recent[len(recent)-1].Percent:
			recent = recent[:0] // the window reset; only what follows counts
			recent = append(recent, p)
		default:
			recent = append(recent, p)
		}
	}
	if len(recent) < 2 || recent[len(recent)-1].At.Sub(recent[0].At) < enough {
		return ""
	}
	first, last := recent[0], recent[len(recent)-1]
	rate := (last.Percent - first.Percent) / last.At.Sub(first.At).Hours()
	if rate < still {
		return "holding steady"
	}
	resets, ok := resetOf(r)
	if !ok {
		return fmt.Sprintf("~%.0f%% an hour", rate)
	}
	left := resets.Sub(at)
	untilFull := time.Duration((100 - last.Percent) / rate * float64(time.Hour))
	if untilFull < left {
		return "full in ~" + widgets.DurationSpan(untilFull)
	}
	return fmt.Sprintf("ends near %.0f%%", last.Percent+rate*left.Hours())
}

func (m *Model) footer(render chrome.FooterRenderer, width int) string {
	hints := []chrome.Hint{{Key: chrome.VerticalKeys, Does: "select"}, {Key: "ctrl+r", Does: "refresh"}, {Key: "esc", Does: "back"}}
	if m.Error != "" {
		hints = []chrome.Hint{{Key: "ctrl+r", Does: "retry"}, {Key: "esc", Does: "back"}}
	}
	var status string
	urgent := true
	switch {
	case m.Loading:
		status, urgent = chrome.DefaultStyles.Faint.Render("loading…"), false
	case m.Error != "":
		status = chrome.DefaultStyles.Error.Render(m.Error)
	case len(m.readings) > 0:
		status, urgent = chrome.DefaultStyles.Faint.Render(m.polled()), false
	}
	return render(width, hints, status, urgent)
}

// polled is how long before the fetch the daemon last polled any account.
func (m *Model) polled() string {
	var newest time.Time
	for _, r := range m.readings {
		if seen, ok := parseStamp(r.ObservedAt); ok && seen.After(newest) {
			newest = seen
		}
	}
	switch age := m.at.Sub(newest); {
	case newest.IsZero():
		return ""
	case age < time.Minute:
		return "checked just now"
	default:
		return "checked " + widgets.DurationSpan(age) + " ago"
	}
}

func (m *Model) Page() terminalui.Page {
	return m.PageWithFooter(chrome.FooterLine)
}

func (m *Model) PageWithFooter(render chrome.FooterRenderer) terminalui.Page {
	var empty string
	lv := m.ListView
	switch {
	case m.Loading:
		empty = "loading quota…"
	case m.Error != "":
		empty = "could not read quota from the daemon"
	default:
		empty = "No quota readings yet. Check back in a few minutes."
	}
	title := chrome.Brand("albedo") + " " + chrome.DefaultStyles.Muted.Render("/quota")
	f := lv.ListFrame(title, chrome.DefaultStyles.Faint.Render("provider limits"), m.footer(render, max(1, m.Width)), empty)
	if r, ok := m.current(); ok {
		f.Summary = m.summary(r)
	}
	return f
}

func (m *Model) Keys(width int, render chrome.FooterRenderer) string {
	return m.footer(render, width)
}
