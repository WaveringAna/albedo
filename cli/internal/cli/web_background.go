package cli

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"albedo/cli/internal/cli/processwatch"
	"albedo/cli/internal/platform/component"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
)

func backgroundWeb(cmd *cobra.Command, deps Dependencies, options webui.Options, save, stop, rotate, noOpen bool) error {
	home := config.HomeDir()
	lock, lockErr := serverLock("web-control")
	if lockErr != nil {
		return lockErr
	}
	defer func() { _ = lock.Close() }()
	unit, serviceErr := loginservice.FindWebForControl(cmd.Context(), home)
	if serviceErr != nil {
		return serviceErr
	}
	if unit.Declared {
		if save || webListenerFlagsChanged(cmd) {
			return externalWebServiceError(unit)
		}
		return declaredWeb(cmd, deps, unit, stop, rotate, noOpen)
	}
	if save || unit.Registered() {
		return managedWeb(cmd, deps, unit, options, save, stop, rotate, noOpen)
	}
	return detachedBackgroundWeb(cmd, deps, options, stop, rotate, noOpen)
}

func detachedBackgroundWeb(cmd *cobra.Command, deps Dependencies, options webui.Options, stop, rotate, noOpen bool) error {
	manifest, manifestErr := webui.ReadManifest(webui.ManifestPath())
	alive := manifestErr == nil && webui.ManifestAliveContext(cmd.Context(), manifest)
	if stop {
		return stopDetachedWeb(cmd, manifest, manifestErr, alive)
	}
	plan, err := planDetachedWeb(cmd, deps.ProjectRoot, manifest, manifestErr, alive, options, rotate)
	if err != nil {
		return err
	}
	manifest, err = applyDetachedWeb(cmd, manifest, manifestErr, alive, rotate, plan)
	if err != nil {
		return err
	}
	return printRunningWebLinks(cmd, deps, manifest, noOpen)
}

type detachedWebPlan struct {
	launch      gatewayLaunch
	options     webui.Options
	upgrade     bool
	restore     bool
	restartLive bool
}

func planDetachedWeb(cmd *cobra.Command, projectRoot string, manifest webui.Manifest, manifestErr error, alive bool, options webui.Options, rotate bool) (detachedWebPlan, error) {
	options, selection, err := applyDetachedSelection(cmd, options, alive, manifest)
	if err != nil {
		return detachedWebPlan{}, err
	}
	// A gateway from another build is replaced with the same options and key,
	// when it is a detached gateway that proves it owns web.json.
	upgrade := alive && checkDetachedUpgrade(cmd, manifest, projectRoot)
	// A failed replacement left the gateway it stopped to be started again.
	restore := !alive && manifestErr == nil && manifest.Restore
	if shouldRelaunchManifest(rotate, upgrade, restore, manifestErr) {
		// Restart how the last server was published, even if it died without
		// removing web.json: its tailscale handler still points at the port.
		// What this command selected explicitly still wins.
		options = relaunchOptions(cmd, manifest, options, selection)
	}
	// A keyless gateway does not hold the key, so a new link needs no restart.
	if rotate && alive {
		if err = provenKeyless(manifest); err != nil {
			return detachedWebPlan{}, err
		}
	}
	restartLive := shouldRestartLiveWeb(alive, upgrade, rotate, manifest)
	var launch gatewayLaunch
	if !alive || restartLive {
		launch, err = prepareDetachedLaunch(manifest, manifestErr, options, projectRoot, rotate, upgrade, restore)
		if err != nil {
			return detachedWebPlan{}, err
		}
	}
	return detachedWebPlan{
		options:     options,
		launch:      launch,
		upgrade:     upgrade,
		restore:     restore,
		restartLive: restartLive,
	}, nil
}

func applyDetachedSelection(cmd *cobra.Command, options webui.Options, alive bool, manifest webui.Manifest) (webui.Options, webSelection, error) {
	selection, err := webGatewaySelection(cmd, true)
	if err != nil {
		return webui.Options{}, webSelection{}, err
	}
	selection.apply(&options)
	if alive && webOptionsConflict(cmd, options, manifest.Options, selection) {
		return webui.Options{}, webSelection{}, errDifferentOptions
	}
	return options, selection, nil
}

func shouldRelaunchManifest(rotate, upgrade, restore bool, manifestErr error) bool {
	return manifestErr == nil && (rotate || upgrade || restore)
}

func shouldRestartLiveWeb(alive, upgrade, rotate bool, manifest webui.Manifest) bool {
	return alive && (upgrade || (rotate && !manifest.NoAuth))
}

func applyDetachedWeb(cmd *cobra.Command, manifest webui.Manifest, manifestErr error, alive, rotate bool, plan detachedWebPlan) (webui.Manifest, error) {
	if plan.restartLive {
		if err := stopLiveGateway(cmd, manifest); err != nil {
			return webui.Manifest{}, err
		}
		alive = false
	}
	// A tailnet gateway that died without cleaning up left its handler
	// pointing at the recorded port, which the replacement may take.
	if (rotate || plan.upgrade || plan.restore) && manifestErr == nil && !alive && staleTailnet(manifest.Options, plan.options) {
		releaseTailnet(cmd, manifest.Port)
	}
	if rotate {
		if err := removeStoredWebKey(); err != nil {
			return webui.Manifest{}, err
		}
	}
	if !alive {
		return launchDetachedWeb(cmd.Context(), manifest, plan.launch, plan.restartLive)
	}
	return manifest, nil
}

func stopDetachedWeb(cmd *cobra.Command, manifest webui.Manifest, manifestErr error, alive bool) error {
	if !alive && manifestErr == nil && manifest.Restore {
		if err := os.Remove(webui.ManifestPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	stopped := false
	if alive {
		if err := stopLiveGateway(cmd, manifest); err != nil {
			return err
		}
		stopped = true
	}
	// A server that died without cleaning up left its handler behind.
	if manifest.TailnetHTTPS {
		releaseTailnet(cmd, manifest.Port)
	}
	message := "Albedo web is not running."
	if stopped {
		message = "Albedo web stopped."
	}
	_, err := fmt.Fprintln(cmd.OutOrStdout(), message)
	return err
}

func webOptionsConflict(cmd *cobra.Command, options, running webui.Options, selection webSelection) bool {
	return webFlagOptionsConflict(cmd, options, running) || webSelectionConflict(options, running, selection)
}

func webFlagOptionsConflict(cmd *cobra.Command, options, running webui.Options) bool {
	flags := cmd.Flags()
	bind := explicitBind(options)
	if flags.Changed("port") && (bind == nil || bind.Port() == "") && options.Port != running.Port {
		return true
	}
	if flags.Changed("local") && options.Local != running.Local {
		return true
	}
	if flags.Changed("public-url") && options.Public != running.Public {
		return true
	}
	if flags.Changed("tailnet-https") && options.TailnetHTTPS != running.TailnetHTTPS {
		return true
	}
	return flags.Changed("allow") && !options.SameAllow(running)
}

func webSelectionConflict(options, running webui.Options, selection webSelection) bool {
	if selection.BindURL != nil && options.BindURL != running.BindURL {
		return true
	}
	return selection.NoAuth != nil && !sameAuthOverride(options, running)
}

func checkDetachedUpgrade(cmd *cobra.Command, manifest webui.Manifest, projectRoot string) bool {
	dist := detachedWebDist(manifest, projectRoot)
	if staleGateway(manifest, dist) {
		if err := detachedReplaceable(manifest); err != nil {
			_, _ = fmt.Fprintln(cmd.ErrOrStderr(), err)
			return false
		}
		return true
	}
	if stuckGateway(manifest, dist) {
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), replaceByHand(manifest))
	}
	return false
}

func prepareDetachedLaunch(manifest webui.Manifest, manifestErr error, options webui.Options, projectRoot string, rotate, upgrade, restore bool) (gatewayLaunch, error) {
	// Everything the new gateway needs is checked while the old one
	// still serves.
	var recorded *webui.Manifest
	if manifestErr == nil && (rotate || upgrade || restore) {
		recorded = &manifest
	}
	launch, err := prepareGateway(recorded, options, projectRoot)
	if err != nil && upgrade {
		return gatewayLaunch{}, fmt.Errorf("albedo web is still running the older build: %w", err)
	}
	return launch, err
}

func stopLiveGateway(cmd *cobra.Command, manifest webui.Manifest) error {
	// A gateway killed after the grace period has exited too, so its
	// replacement starts. One that may still serve keeps web.json.
	exited, err := stopGateway(cmd.Context(), manifest)
	if !exited {
		return err
	}
	if err != nil {
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), err)
	}
	return nil
}

func removeStoredWebKey() error {
	// Revoke the stored key even when no running gateway uses it, so an old
	// link stays dead once sign-in returns.
	if err := os.Remove(webui.KeyPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

func launchDetachedWeb(ctx context.Context, manifest webui.Manifest, launch gatewayLaunch, restartLive bool) (webui.Manifest, error) {
	if restartLive {
		// This command stopped a working gateway: a failed start keeps its
		// settings for the next albedo web.
		return startReplacement(ctx, manifest, launch)
	}
	if err := startWebGateway(ctx, launch); err != nil {
		return webui.Manifest{}, err
	}
	return webui.ReadManifest(webui.ManifestPath())
}

// provenKeyless checks a live record that claims no sign-in before a new link
// revokes the key without restarting it. Only the gateway that wrote the
// record can say it does not hold the key: on an unproven record's word, the
// key could be deleted while a gateway that holds it keeps accepting it. A
// record that claims sign-in needs no check here, since its stop proves it.
func provenKeyless(manifest webui.Manifest) error {
	if manifest.NoAuth && !gatewayOwned(manifest) {
		return handStop(errUnprovenGateway, manifest)
	}
	return nil
}

// relaunchOptions starts from the options a recorded gateway ran with and
// applies the flags this command changed, then the bind URL and sign-in
// selection from flags, environment, or web.toml. A changed option clears a
// recorded one it cannot be combined with.
//
// The recorded no-sign-in choice is dropped when it would reach past loopback
// for the first time (limitInheritedNoAuth, limitRecordedNoAuth).
func relaunchOptions(cmd *cobra.Command, manifest webui.Manifest, requested webui.Options, selection webSelection) webui.Options {
	recorded := manifest.Options
	options := recorded
	flags := cmd.Flags()
	if flags.Changed("port") {
		options.Port = requested.Port
	}
	if flags.Changed("allow") {
		options.Allow, options.Local = requested.Allow, false
	}
	if flags.Changed("local") {
		options.Local = requested.Local
		if options.Local {
			options.Allow, options.TailnetHTTPS = nil, false
		}
	}
	if flags.Changed("public-url") {
		options.Public, options.TailnetHTTPS = requested.Public, false
	}
	if flags.Changed("tailnet-https") && requested.TailnetHTTPS != options.TailnetHTTPS {
		options.TailnetHTTPS, options.Public = requested.TailnetHTTPS, ""
		if options.TailnetHTTPS {
			options.Local = false
		}
	}
	// A recorded public origin of a tailnet-https gateway is its claim, which
	// goes with the tailnet handler.
	if recorded.TailnetHTTPS && !options.TailnetHTTPS && !flags.Changed("public-url") {
		options.Public = ""
	}
	selection.apply(&options)
	limitInheritedNoAuth(recorded, &options, selection)
	limitRecordedNoAuth(manifest, &options, selection)
	return options
}

// staleTailnet reports whether a relaunch stops using the tailscale serve
// handler the recorded gateway claimed.
func staleTailnet(recorded, relaunch webui.Options) bool {
	return recorded.TailnetHTTPS && (!relaunch.TailnetHTTPS || relaunch.Port != recorded.Port)
}

// errDifferentOptions is a running gateway whose options this command would
// change. Only a stop changes them.
var errDifferentOptions = errors.New("albedo web is already serving with different options; run albedo web --stop first")

// errUnprovenListener is a recorded listener that did not prove it is the
// gateway, so it gets no sign-in link: the key would sign a stranger in.
var errUnprovenListener = errors.New("albedo web cannot prove that the listener in web.json is its gateway, so it printed no sign-in link")

// printRunningWebLinks prints the links of the gateway recorded in manifest.
// A keyed link goes only to a listener that proves it is that gateway, which
// a gateway in a terminal or under a service manager can do even though this
// command may not replace it.
func printRunningWebLinks(cmd *cobra.Command, deps Dependencies, manifest webui.Manifest, noOpen bool) error {
	urlOnly, _ := cmd.Flags().GetBool("print-url")
	if manifest.NoAuth && !urlOnly {
		return printWebLinks(cmd, deps, "", manifest, noOpen)
	}
	if !webui.ProveGatewayContext(cmd.Context(), manifest) {
		return handStop(errUnprovenListener, manifest)
	}
	var key []byte
	if !manifest.NoAuth {
		var err error
		key, err = os.ReadFile(webui.KeyPath())
		if err != nil {
			return err
		}
	}
	if urlOnly {
		listener, err := url.Parse(manifest.URL)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(cmd.OutOrStdout(), webui.LaunchLink(listener, string(key)))
		return err
	}
	return printWebLinks(cmd, deps, string(key), manifest, noOpen)
}

// serveArgs is the command line that starts this server in the background, so
// the child reaches the same networks and prints the same origin. A recorded
// origin that no longer parses is left out, rather than handed to the child to
// reject.
func serveArgs(options webui.Options) []string {
	args := append([]string{"--serve"}, webGatewayArgs(options)...)
	for _, network := range options.Allow {
		args = append(args, "--allow", network)
	}
	if options.Local {
		args = append(args, "--local")
	}
	switch public := options.PublicOrigin(); {
	case options.TailnetHTTPS:
		args = append(args, "--tailnet-https")
	case public != nil:
		args = append(args, "--public-url", public.String())
	}
	return args
}

// webGrace is how long a background server may take to start or stop: a claim
// on tailscale serve runs up to five tailscale commands.
const webGrace = 30 * time.Second

// releaseTailnet removes the tailscale serve handler for the listener on port,
// even after Ctrl-C, and says so when it cannot.
func releaseTailnet(cmd *cobra.Command, port int) {
	if err := webui.NewServe(port).Release(context.WithoutCancel(cmd.Context())); err != nil {
		_, _ = fmt.Fprintf(cmd.ErrOrStderr(), "could not remove the tailscale serve handler: %v\n", err)
	}
}

// webDestination is one address a gateway is reached at.
type webDestination struct {
	origin *url.URL
	// kind is where it is printed: "main", "tailnet" or "network".
	kind string
	// reachable is an address another device can use, worth a QR code.
	reachable bool
}

// webDestinations lists where the gateway in manifest is reached: its main
// origin (the public one, else the listener), its tailnet name, and its
// network addresses. It also returns the listener itself.
func webDestinations(manifest webui.Manifest) (*url.URL, []webDestination, error) {
	listener, err := url.Parse(manifest.URL)
	if err != nil {
		return nil, nil, err
	}
	public := manifest.PublicOrigin()
	destinations := []webDestination{{origin: listener, kind: "main"}}
	if public != nil {
		destinations[0] = webDestination{origin: public, kind: "main", reachable: true}
	}
	tailnetPublic := manifest.PublicOnTailnet()
	if len(manifest.Names) > 0 && !tailnetPublic {
		destinations = append(destinations, webDestination{origin: webui.HTTPOrigin(manifest.Names[0], manifest.Port), kind: "tailnet", reachable: true})
	}
	for _, address := range manifest.Addresses {
		if tailnetPublic && webui.TailscaleNetwork.Contains(net.ParseIP(address)) {
			continue
		}
		destinations = append(destinations, webDestination{origin: webui.HTTPOrigin(address, manifest.Port), kind: "network", reachable: true})
	}
	return listener, destinations, nil
}

// proveDestination reports whether origin reaches the gateway in manifest.
// Tests replace it.
var proveDestination = webui.ProveAt

// proveDestinations checks every origin at once, each within the identity
// client's short timeout, so the command waits for the slowest check only.
func proveDestinations(manifest webui.Manifest, origins []*url.URL) map[string]bool {
	proven := make([]bool, len(origins))
	var wait sync.WaitGroup
	for i, origin := range origins {
		wait.Go(func() { proven[i] = proveDestination(manifest, origin) })
	}
	wait.Wait()
	out := map[string]bool{}
	for i, origin := range origins {
		out[origin.String()] = proven[i]
	}
	return out
}

// webLine is one printed link.
type webLine struct {
	kind, link string
}

// webLinks is what printWebLinks prints, opens and draws.
type webLinks struct {
	// direct is the signed link to the listener, printed when another
	// link had to go without the key; empty otherwise.
	direct string
	// open is the link the browser opens.
	open string
	// qr is the link drawn as a QR code, empty for none.
	qr    string
	lines []webLine
}

// planWebLinks decides each link. A link carries the key only when its own
// address proved it reaches this gateway, so a proxy pointing at another
// backend never receives it. Unproven addresses are still printed, without
// the key, with the signed direct link beside them. The browser opens the
// main link when it is proven and the direct link otherwise; the QR code
// shows the first proven link another device can reach, or nothing. Without a
// key, nothing needs proof.
func planWebLinks(key string, listener *url.URL, destinations []webDestination, proven func(*url.URL) bool) (webLinks, error) {
	signed := func(origin *url.URL) bool { return key == "" || proven(origin) }
	if !signed(listener) {
		return webLinks{}, errUnprovenListener
	}
	var plan webLinks
	unproven := false
	for _, destination := range destinations {
		link := webui.LaunchLink(destination.origin, "")
		if signed(destination.origin) {
			link = webui.LaunchLink(destination.origin, key)
			if destination.reachable && plan.qr == "" {
				plan.qr = link
			}
		} else {
			unproven = true
		}
		plan.lines = append(plan.lines, webLine{kind: destination.kind, link: link})
	}
	direct := webui.LaunchLink(listener, key)
	if unproven {
		plan.direct = direct
	}
	plan.open = plan.lines[0].link
	if !signed(destinations[0].origin) {
		plan.open = direct
	}
	return plan, nil
}

// printWebLinks prints the link that signs this machine in, the links other
// devices reach the server by, and a QR code of the first of those that
// proved it reaches this gateway.
func printWebLinks(cmd *cobra.Command, deps Dependencies, key string, manifest webui.Manifest, noOpen bool) error {
	out := cmd.OutOrStdout()
	listener, destinations, err := webDestinations(manifest)
	if err != nil {
		return err
	}
	proven := map[string]bool{}
	if key != "" {
		origins := []*url.URL{listener}
		for _, destination := range destinations {
			origins = append(origins, destination.origin)
		}
		proven = proveDestinations(manifest, origins)
	}
	plan, err := planWebLinks(key, listener, destinations, func(origin *url.URL) bool { return proven[origin.String()] })
	if err != nil {
		return err
	}
	for _, line := range plan.lines {
		switch line.kind {
		case "main":
			if _, err := fmt.Fprintf(out, "Albedo web is serving at %s\n", line.link); err != nil {
				return err
			}
		case "tailnet":
			_, _ = fmt.Fprintf(out, "  on your tailnet: %s\n", line.link)
		default:
			_, _ = fmt.Fprintf(out, "  on the network: %s\n", line.link)
		}
	}
	if plan.direct != "" {
		_, _ = fmt.Fprintf(out, "Links without a key could not be checked as this gateway. Sign in from the direct link: %s\n", plan.direct)
	}
	if plan.qr != "" {
		if code := terminalQR(out, plan.qr); code != "" {
			_, _ = fmt.Fprintf(out, "\n%s", code)
		}
	}
	if !noOpen && deps.Terminal != nil && deps.Terminal.OpenBrowser != nil {
		deps.Terminal.OpenBrowser(plan.open)
	}
	return nil
}

// A running gateway keeps the binary it started from but reads the web files
// from disk, so after an upgrade it serves the new page without the tags and
// headers the new page expects. A detached gateway that records another build
// or another web files directory in web.json is replaced with the same
// options instead of reused.
//
// A replacement is automatic, so it must not do what the user did not choose:
// it signals only a detached gateway that proves it owns web.json, it checks
// what the new gateway needs before the old one stops, it keeps the bound
// port, and it does not carry a no-sign-in choice the old gateway only used on
// loopback onto a wider listener.

// gatewayExecutable is the albedo-web a detached gateway runs: this process
// when it is albedo-web, and otherwise albedo-web of this installation. Tests
// replace it.
var gatewayExecutable = func() (string, error) {
	self, err := os.Executable()
	if err == nil && filepath.Base(self) == "albedo-web" {
		return self, nil
	}
	return component.Path("web")
}

// webBuild identifies the executable a gateway started now runs, which it
// records in web.json. It is empty when that file cannot be read, and then
// nothing is replaced. Tests replace it.
var webBuild = sync.OnceValue(func() string {
	path, err := gatewayExecutable()
	if err != nil {
		return ""
	}
	return webui.ExecutableBuild(path)
})

// gatewayLaunch is a detached gateway to start: the executable, its command
// line, and the web files directory it serves (ALBEDO_WEB_DIST).
type gatewayLaunch struct {
	Executable string
	WebDist    string
	Args       []string
}

// startWebGateway starts a detached gateway and returns once it serves.
// Tests replace it.
var startWebGateway = func(ctx context.Context, launch gatewayLaunch) error {
	var env []string
	if launch.WebDist != "" {
		env = append(env, "ALBEDO_WEB_DIST="+launch.WebDist)
	}
	return startExecutable(ctx, launch.Executable, launch.Args, env, filepath.Join(config.HomeDir(), "web.log"), func(pid int) bool {
		manifest, _ := webui.ReadManifest(webui.ManifestPath())
		return manifest.PID == pid && webui.ManifestAliveContext(ctx, manifest)
	})
}

// prepareGateway resolves and checks what a detached gateway with options
// needs: the listener, the executable, and a web files directory with its
// page. A replacement calls it before the recorded gateway stops, so a missing
// piece leaves that gateway serving. recorded is the gateway being replaced or
// restored, or nil for a fresh start.
func prepareGateway(recorded *webui.Manifest, options webui.Options, projectRoot string) (gatewayLaunch, error) {
	if err := validateWebListener(options); err != nil {
		return gatewayLaunch{}, err
	}
	executable, err := gatewayExecutable()
	if err != nil {
		return gatewayLaunch{}, fmt.Errorf("cannot find albedo-web: %w", err)
	}
	if info, statErr := os.Stat(executable); statErr != nil || info.IsDir() {
		return gatewayLaunch{}, fmt.Errorf("cannot find albedo-web at %s", executable)
	}
	dist, err := selectWebDist(recorded, projectRoot)
	if err != nil {
		return gatewayLaunch{}, err
	}
	args := serveArgs(options)
	if recorded != nil {
		if port := replacementPort(*recorded, options); port != 0 {
			args = append(args, "--replace-port", strconv.Itoa(port))
		}
	}
	return gatewayLaunch{Executable: executable, Args: args, WebDist: dist}, nil
}

// selectWebDist is the web files directory a detached gateway started now
// serves, as an absolute path: ALBEDO_WEB_DIST from this shell, else the
// directory the recorded gateway served, else web/dist in the checkout. The
// first with an index.html wins. The staleness check, the launch, and the
// check after the start all use it, so they agree on which files are current.
func selectWebDist(recorded *webui.Manifest, projectRoot string) (string, error) {
	var candidates []string
	if dist := os.Getenv("ALBEDO_WEB_DIST"); dist != "" {
		candidates = append(candidates, dist)
	}
	// The recorded directory keeps a gateway started with ALBEDO_WEB_DIST
	// serving the same files when this shell does not set it.
	if recorded != nil && recorded.WebDist != "" {
		candidates = append(candidates, recorded.WebDist)
	}
	candidates = append(candidates, filepath.Join(projectRoot, "web", "dist"))
	for _, dist := range candidates {
		if info, err := fs.Stat(os.DirFS(dist), "index.html"); err == nil && !info.IsDir() {
			return absolutePath(dist), nil
		}
	}
	return "", fmt.Errorf("the web client is not built (%s has no index.html); set ALBEDO_WEB_DIST or run npm ci && npm run build in web/", strings.Join(candidates, ", "))
}

// detachedWebDist is the web files directory a restart of the recorded
// gateway would serve when this command starts it, and empty for a gateway a
// service manager starts with its own environment, or when no directory
// qualifies.
func detachedWebDist(manifest webui.Manifest, projectRoot string) string {
	if manifest.Mode != webui.LaunchDetached {
		return ""
	}
	dist, _ := selectWebDist(&manifest, projectRoot)
	return dist
}

func absolutePath(path string) string {
	if absolute, err := filepath.Abs(path); err == nil {
		return absolute
	}
	return path
}

// errReplaceByHand is a stale gateway that an automatic replacement must not
// signal: it cannot prove it is this home's detached gateway, or it runs in a
// terminal or under a service manager. Neither may albedo web --stop signal a
// gateway that cannot prove it, so the user stops it where it runs.
var errReplaceByHand = errors.New("albedo web is running an older build that this command cannot replace")

// upgradeTarget names what a restart brings a gateway up to: this build and,
// for a gateway this command starts, the web files directory dist. An empty
// dist leaves the directory to the gateway's launcher.
func upgradeTarget(dist string) string {
	build := webBuild()
	if build == "" || dist == "" {
		return build
	}
	return build + "\n" + dist
}

// outdated reports whether a gateway runs another build than this one, or
// serves another web files directory than dist. An update can change only the
// web files. A gateway that recorded no directory, or an empty dist, proves
// nothing about the files.
func outdated(manifest webui.Manifest, dist string) bool {
	build := webBuild()
	return manifest.RunsOtherBuild(build) || build != "" && dist != "" && manifest.WebDist != "" && manifest.WebDist != dist
}

// staleGateway reports whether a live gateway differs from what a restart
// would start (outdated). A gateway that one restart already failed to bring
// up to the same target is not stale again: restarting it would repeat the
// failure.
func staleGateway(manifest webui.Manifest, dist string) bool {
	return outdated(manifest, dist) && manifest.FailedUpgrade != upgradeTarget(dist)
}

// stuckGateway reports whether a restart already failed to bring the live
// gateway up to the same target.
func stuckGateway(manifest webui.Manifest, dist string) bool {
	return webBuild() != "" && manifest.FailedUpgrade == upgradeTarget(dist) && outdated(manifest, dist)
}

// gatewayOwned reports whether the process recorded in manifest is this home's
// gateway: the listener answers the manifest's challenge for the recorded
// process, and on Linux the process runs albedo-web. Tests replace it.
var gatewayOwned = func(manifest webui.Manifest) bool {
	return webui.ProveGateway(manifest) && processRunsGateway(manifest.PID)
}

// processRunsGateway reports whether pid runs an albedo-web
// (processRunsImage).
func processRunsGateway(pid int) bool { return processRunsImage(pid, gatewayImage) }

// processRunsImage reads the executable of pid where /proc shows it. A
// process whose executable cannot be read passes, since the proof over HTTP
// already named it.
func processRunsImage(pid int, image func(string) bool) bool {
	if runtime.GOOS != "linux" {
		return true
	}
	target, err := os.Readlink(filepath.Join("/proc", strconv.Itoa(pid), "exe"))
	if err != nil {
		return true
	}
	return image(target)
}

// gatewayImage reports whether an executable path, as /proc reports it, is an
// albedo-web. An upgrade replaces the file, which /proc then names with a
// " (deleted)" suffix, and Nix wraps the binary as .albedo-web-wrapped.
func gatewayImage(target string) bool {
	return strings.Contains(filepath.Base(target), "albedo-web")
}

// detachedReplaceable decides whether a live stale gateway may be stopped and
// started again by this command. Only a detached gateway that proves it owns
// web.json may be: a foreground one belongs to its terminal or service
// manager, and a process that cannot prove it is the gateway may be an
// unrelated program that took the recorded PID and port.
func detachedReplaceable(manifest webui.Manifest) error {
	if manifest.Mode != webui.LaunchDetached || !gatewayOwned(manifest) {
		return handStop(errReplaceByHand, manifest)
	}
	return nil
}

// replaceByHand is how the user replaces a stale gateway that a restart
// already failed to bring up: --stop for a detached gateway that proves
// itself, and the hand procedure otherwise.
func replaceByHand(manifest webui.Manifest) error {
	if err := detachedReplaceable(manifest); err != nil {
		return err
	}
	return fmt.Errorf("%w; run albedo web --stop, then albedo web", errReplaceByHand)
}

// replacementPort is the port a gateway started in place of recorded binds
// when it restarts the same listener on any free port: the port the recorded
// gateway took, so links that point at it keep working. It is 0 otherwise. The
// bind URL keeps asking for port 0, so web.json still matches the selection in
// web.toml, and a fresh start asks for any free port.
func replacementPort(recorded webui.Manifest, options webui.Options) int {
	bind := explicitBind(options)
	if bind == nil || bind.Port() != "0" || options.BindURL != recorded.BindURL {
		return 0
	}
	return recorded.Port
}

// limitRecordedNoAuth drops a recorded no-sign-in choice when the recorded
// gateway only served loopback and the relaunch may listen beyond it. A
// gateway started with automatic binding while Tailscale was down serves
// loopback with the same recorded options it would use on the tailnet, so the
// recorded options alone do not show whether no-sign-in was chosen for a wider
// listener. A record from before the gateway noted its listener counts as
// loopback only. A no-sign-in selection this command makes still wins.
func limitRecordedNoAuth(recorded webui.Manifest, options *webui.Options, selection webSelection) {
	if selection.NoAuth != nil || !explicitlyKeyless(*options) || loopbackOnly(*options) || recorded.ServedBeyondLoopback() {
		return
	}
	options.NoAuthOverride = nil
}

// replacementOptions is what an automatic replacement of a recorded gateway
// starts with: its options, without a no-sign-in choice it only used on
// loopback when the replacement may listen beyond it. prepareGateway keeps
// the bound port (replacementPort).
func replacementOptions(recorded webui.Manifest) webui.Options {
	options := recorded.Options
	limitRecordedNoAuth(recorded, &options, webSelection{})
	return options
}

// replaceDetached stops the recorded gateway and starts launch in its place
// once the old gateway is known to have exited, killed or not. A gateway that
// may still serve keeps its record. When the replacement does not come up, it
// writes the recorded gateway back as one to restore, so the next albedo web
// starts it with its options, and says that the gateway is down.
func replaceDetached(ctx context.Context, recorded webui.Manifest, launch gatewayLaunch) error {
	if exited, err := stopGateway(ctx, recorded); !exited {
		return err
	}
	_, err := startReplacement(ctx, recorded, launch)
	return err
}

func startReplacement(ctx context.Context, recorded webui.Manifest, launch gatewayLaunch) (webui.Manifest, error) {
	err := startWebGateway(ctx, launch)
	var replacement webui.Manifest
	if err == nil {
		replacement, err = webui.ReadManifest(webui.ManifestPath())
	}
	if err != nil {
		restore := recorded
		restore.PID, restore.Restore = 0, true
		if writeErr := webui.WriteManifest(webui.ManifestPath(), restore); writeErr != nil {
			err = errors.Join(err, fmt.Errorf("could not keep its settings: %w", writeErr))
		}
		return webui.Manifest{}, fmt.Errorf("albedo web is down: it was stopped to start another build, and the replacement did not start: %w. Run albedo web to start it again with its previous settings", err)
	}
	return replacement, checkUpgraded(replacement, launch.WebDist, "albedo web --stop, then albedo web")
}

// checkUpgraded reports an error when a gateway restarted to run this build
// and serve dist records another build or directory. It marks the gateway so
// later commands do not repeat the restart, and names what to run by hand. An
// empty dist checks the build only.
func checkUpgraded(replacement webui.Manifest, dist, byHand string) error {
	if webBuild() == "" || !outdated(replacement, dist) {
		return nil
	}
	replacement.FailedUpgrade = upgradeTarget(dist)
	if err := webui.WriteManifest(webui.ManifestPath(), replacement); err != nil {
		return fmt.Errorf("albedo web restarted but still runs another build, and web.json could not record it: %w", err)
	}
	return fmt.Errorf("albedo web restarted but still runs another build; run %s", byHand)
}

// serviceByHand is what restarts a CLI login service gateway by hand.
func serviceByHand(unit loginservice.WebUnit) string {
	if loginservice.UsesLaunchd() {
		return "launchctl kickstart -k gui/" + strconv.Itoa(os.Getuid()) + "/" + unit.Name()
	}
	return "systemctl --user daemon-reload && systemctl --user restart " + unit.Name()
}

// restartStaleService restarts a CLI login service whose gateway runs another
// build, after checking that the loaded definition starts this installation
// and that it will not carry a no-sign-in choice onto a wider listener, and
// checks that the restart brought up this build.
func restartStaleService(ctx context.Context, unit loginservice.WebUnit, manifest webui.Manifest) error {
	if err := prepareServiceRestart(ctx, unit, manifest); err != nil {
		return err
	}
	replacement, err := restartService(ctx, unit)
	if err != nil {
		return err
	}
	return checkUpgraded(replacement, "", serviceByHand(unit))
}

// restartService stops and starts a CLI login service and waits for the
// manifest of the gateway it brings up.
func restartService(ctx context.Context, unit loginservice.WebUnit) (webui.Manifest, error) {
	if err := unit.Stop(ctx); err != nil {
		return webui.Manifest{}, err
	}
	if err := unit.Start(ctx); err != nil {
		return webui.Manifest{}, err
	}
	return waitWebManifest(ctx)
}

// prepareServiceRestart checks a CLI login service before a restart for a
// build difference. The manager may still run a definition older than the file
// (a refresh whose daemon-reload failed), and restarting that would start the
// old build again. The saved options are guarded like a detached replacement.
func prepareServiceRestart(ctx context.Context, unit loginservice.WebUnit, manifest webui.Manifest) error {
	starts, err := unit.LoadedStartsThisInstallation(ctx)
	if err != nil {
		return err
	}
	if !starts {
		manifest.FailedUpgrade = upgradeTarget("")
		_ = webui.WriteManifest(webui.ManifestPath(), manifest)
		return fmt.Errorf("%s still runs another build's definition; run %s", unit.Name(), serviceByHand(unit))
	}
	saved, err := installedWebOptions(unit)
	if err != nil {
		return err
	}
	guarded := saved
	limitRecordedNoAuth(manifest, &guarded, webSelection{})
	if sameAuthOverride(saved, guarded) {
		return nil
	}
	return unit.Refresh(ctx, serviceArgs(guarded)...)
}

// serviceArgs is the command line a CLI login service starts the gateway with.
func serviceArgs(options webui.Options) []string {
	args := webGatewayArgs(options)
	if options.Local {
		args = append(args, "--local")
	}
	for _, network := range options.Allow {
		args = append(args, "--allow", network)
	}
	return args
}

// ReplaceStaleWeb restarts a running gateway from another build, for a client
// that has just restarted the daemon after an upgrade. It reports whether it
// restarted one. It leaves alone a gateway of this build, a service another
// tool declares (that tool restarts it when its package changes), a CLI
// service that starts a different installation, and a gateway that another
// albedo web command is changing. A gateway it may not signal is left running
// and reported as errReplaceByHand.
func ReplaceStaleWeb(ctx context.Context, projectRoot string) (bool, error) {
	lock, err := serverLock("web-control")
	if err != nil {
		return false, nil
	}
	defer func() { _ = lock.Close() }()
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err != nil || !webui.ManifestAliveContext(ctx, manifest) || !staleGateway(manifest, detachedWebDist(manifest, projectRoot)) {
		return false, nil
	}
	unit, err := loginservice.FindWebForControl(ctx, config.HomeDir())
	if err != nil {
		return false, err
	}
	switch {
	case unit.Declared:
		return false, nil
	case unit.Registered():
		if !unit.StartsThisInstallation() || manifest.Mode == webui.LaunchDetached || manifest.Mode == webui.LaunchForeground {
			return false, nil
		}
		err = restartStaleService(ctx, unit, manifest)
		return err == nil, err
	}
	if err = detachedReplaceable(manifest); err != nil {
		return false, err
	}
	launch, err := prepareGateway(&manifest, replacementOptions(manifest), projectRoot)
	if err != nil {
		return false, fmt.Errorf("albedo web is still running the older build: %w", err)
	}
	err = replaceDetached(ctx, manifest, launch)
	return err == nil, err
}

// startDetached runs this executable in the background with args. See
// startExecutable.
func startDetached(parent context.Context, args []string, logPath string, ready func(int) bool) error {
	executable, err := os.Executable()
	if err != nil {
		return err
	}
	return startExecutable(parent, executable, args, nil, logPath, ready)
}

// startExecutable waits until the child owns its ready manifest, or stops a
// failed start. env adds to this process's environment.
func startExecutable(parent context.Context, executable string, args, env []string, logPath string, ready func(int) bool) error {
	logRoot, err := os.OpenRoot(filepath.Dir(logPath))
	if err != nil {
		return err
	}
	defer func() { _ = logRoot.Close() }()
	logBase := filepath.Base(logPath)
	output, err := logRoot.OpenFile(logBase, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	defer func() { _ = output.Close() }()
	child := exec.CommandContext(context.WithoutCancel(parent), executable, args...) //nolint:gosec // G204: launches current albedo binary or configured server
	if len(env) > 0 {
		child.Env = append(os.Environ(), env...)
	}
	child.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	child.Stdout, child.Stderr = output, output
	if err := child.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- child.Wait() }()
	ctx, cancel := context.WithTimeout(parent, webGrace)
	defer cancel()
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for {
		if ready(child.Process.Pid) {
			return nil
		}
		select {
		case err := <-done:
			output, _ := logRoot.ReadFile(logBase)
			return fmt.Errorf("server did not start: %s (%w)", strings.TrimSpace(string(output)), err)
		case <-ctx.Done():
			// The child is this command's own: signal it through its process
			// handle, which never reaches a process that later takes its PID,
			// and let the goroutine above reap it.
			stopChild(child.Process, done)
			return fmt.Errorf("server startup: %w (check %s)", ctx.Err(), logPath)
		case <-ticker.C:
		}
	}
}

// stopChild ends a child of this command that failed to start: SIGTERM so it
// can release its listener and tailscale handler, then SIGKILL after the grace
// period. done receives once the child has been reaped.
func stopChild(process *os.Process, done <-chan error) {
	if process.Signal(syscall.SIGTERM) == nil {
		select {
		case err := <-done:
			_ = err
			return
		case <-time.After(webGrace):
		}
	}
	_ = process.Kill()
	err := <-done
	_ = err
}

// openProcess holds the process with a PID. Tests replace it.
var openProcess = processwatch.Open

// killGrace is how long a killed gateway may take to exit.
const killGrace = 5 * time.Second

// errUnprovenGateway is a recorded process that did not prove it is this
// home's gateway, so this command signals nothing. It is returned inside a
// handStopError that says how to end the gateway instead.
var errUnprovenGateway = errors.New("albedo web cannot prove that the process in web.json is its gateway, so it was not stopped")

// handStopCase is why a recorded gateway must be ended by hand.
type handStopCase int

const (
	// handStopTerminal is a gateway running in a terminal.
	handStopTerminal handStopCase = iota
	// handStopService is a gateway a service manager runs.
	handStopService
	// handStopOlder is a gateway from a release before the ownership
	// check, which records no secret.
	handStopOlder
	// handStopUnknown is a record whose process did not prove it is the
	// gateway: it may be another program that took the PID or port.
	handStopUnknown
)

// handStopGuide is where docs/web.md gives the procedure.
const handStopGuide = `"Stop a gateway by hand" in docs/web.md`

// handStopError is a refusal to act on a recorded gateway, with how the user
// ends it instead.
type handStopError struct {
	err  error
	kind handStopCase
	// unit names the service, when known.
	unit string
	pid  int
}

func (e *handStopError) Unwrap() error { return e.err }

func (e *handStopError) Error() string {
	var how string
	switch e.kind {
	case handStopTerminal:
		how = fmt.Sprintf("it runs in a terminal (pid %d); press Ctrl-C there", e.pid)
	case handStopService:
		manager := "its service manager"
		if e.unit != "" {
			manager = e.unit
		}
		how = fmt.Sprintf("it runs under %s (pid %d); stop it there", manager, e.pid)
	case handStopOlder:
		how = fmt.Sprintf("it is a gateway from a release before the ownership check (pid %d); if it runs in a terminal, press Ctrl-C there, otherwise end it as %s describes", e.pid, handStopGuide)
	case handStopUnknown:
		how = fmt.Sprintf("pid %d may be another program now; check it as %s describes", e.pid, handStopGuide)
	default:
		how = fmt.Sprintf("pid %d may be another program now; check it as %s describes", e.pid, handStopGuide)
	}
	return e.err.Error() + "; " + how + ", then run albedo web"
}

// handStop wraps err with the way to end the gateway in manifest by hand.
func handStop(err error, manifest webui.Manifest) error {
	switch {
	case manifest.Secret == "" || manifest.Mode == "":
		return &handStopError{err: err, pid: manifest.PID, kind: handStopOlder}
	case manifest.Mode == webui.LaunchForeground:
		return &handStopError{err: err, pid: manifest.PID, kind: handStopTerminal}
	case manifest.Mode == webui.LaunchService:
		var name string
		if unit, findErr := loginservice.FindWeb(config.HomeDir()); findErr == nil && unit.Registered() {
			name = unit.Name()
		}
		return &handStopError{err: err, pid: manifest.PID, kind: handStopService, unit: name}
	default:
		return &handStopError{err: err, pid: manifest.PID, kind: handStopUnknown}
	}
}

// recordedServer is a server this command found by its record rather than
// started: the web gateway (web.json) or the proxy (proxy.json). It may be
// signalled only after it proves it wrote the record.
type recordedServer struct {
	// name is the command that runs it, for messages.
	name string
	// owned reports whether the recorded process proves it is this server.
	owned func(webui.Manifest) bool
	// refuse is the refusal when it does not.
	refuse func(webui.Manifest) error
}

// webGateway is the gateway recorded in web.json.
var webGateway = recordedServer{
	name:   "albedo web",
	owned:  func(m webui.Manifest) bool { return gatewayOwned(m) },
	refuse: func(m webui.Manifest) error { return handStop(errUnprovenGateway, m) },
}

// stopGateway is the one way the web commands stop a recorded gateway
// (recordedServer.stop).
func stopGateway(ctx context.Context, manifest webui.Manifest) (exited bool, err error) {
	return webGateway.stop(ctx, manifest)
}

// stop is the one way a command stops a recorded server. It holds the process
// before it checks the server's proof and signals only through that hold, so
// a process that takes the PID after the proof, during the grace period, or
// before the kill gets no signal. Where no such hold exists (outside Linux),
// it asks the proven server to stop itself and does not escalate. It reports
// whether the server is known to have exited. A server killed after the grace
// period has exited, with an error that says so. One that was asked to stop
// but whose exit was not established may still serve.
func (s recordedServer) stop(ctx context.Context, manifest webui.Manifest) (exited bool, err error) {
	handle, err := openProcess(manifest.PID)
	switch {
	case errors.Is(err, processwatch.ErrGone):
		return true, nil
	case errors.Is(err, processwatch.ErrUnavailable):
		return s.requestStop(ctx, manifest)
	case err != nil:
		return false, err
	}
	defer func() { _ = handle.Close() }()
	if !s.owned(manifest) {
		return false, s.refuse(manifest)
	}
	switch err := handle.Signal(syscall.SIGTERM); {
	case errors.Is(err, processwatch.ErrGone):
		return true, nil
	case err != nil:
		return false, err
	}
	if handle.Wait(webGrace) {
		return true, nil
	}
	if err := handle.Signal(syscall.SIGKILL); err != nil && !errors.Is(err, processwatch.ErrGone) {
		return false, fmt.Errorf("%s (pid %d) did not stop, and it could not be killed: %w", s.name, manifest.PID, err)
	}
	if handle.Wait(killGrace) {
		return true, fmt.Errorf("%s (pid %d) did not stop in time, so it was killed", s.name, manifest.PID)
	}
	return false, fmt.Errorf("%s (pid %d) did not exit after it was killed", s.name, manifest.PID)
}

// requestStop asks a proven server to stop itself and waits for its process
// to exit. It watches for the exit before it sends the request, so an exit
// right after the request is not missed. A server that has not exited by the
// deadline is reported as not exited rather than killed.
func (s recordedServer) requestStop(ctx context.Context, manifest webui.Manifest) (exited bool, err error) {
	wait := processwatch.PIDPoll(manifest.PID).Wait
	switch watch, err := processwatch.WatchExit(manifest.PID); {
	case errors.Is(err, processwatch.ErrGone):
		return true, nil
	case err == nil:
		defer func() { _ = watch.Close() }()
		wait = watch.Wait
	}
	switch err := webui.RequestStopContext(ctx, manifest); {
	case errors.Is(err, webui.ErrUnproven):
		return false, s.refuse(manifest)
	case errors.Is(err, webui.ErrStopUnanswered):
		// The request may have reached the server, which may be stopping:
		// its exit decides.
	case err != nil:
		return false, err
	}
	if wait(webGrace) {
		return true, nil
	}
	return false, fmt.Errorf("%s (pid %d) did not exit after it was asked to stop; end it as %s describes", s.name, manifest.PID, handStopGuide)
}
