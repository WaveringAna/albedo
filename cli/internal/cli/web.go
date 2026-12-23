package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

type webRunOptions struct {
	publicURL    string
	allow        []string
	port         int
	replacePort  int
	noOpen       bool
	save         bool
	local        bool
	foreground   bool
	serve        bool
	stop         bool
	newLink      bool
	tailnetHTTPS bool
	service      bool
}

func newWeb(deps Dependencies) *cobra.Command {
	var opts webRunOptions
	command := &cobra.Command{Use: "web", Short: "serve the browser client", Long: `Serve the browser client and open it. The daemon is found or started as for
the terminal client. Open the printed link in your browser. A loopback-only
listener needs no sign-in. Shared and published listeners require sign-in by
default. Keep sign-in links private. The web server keeps running
after this command exits.
Use --stop to stop it, --new-link to sign browsers out, or --foreground to
serve in this terminal until Ctrl-C.

Use install to run at login, status to inspect the gateway and service, and
uninstall to remove the CLI-installed service.

In a terminal it also draws a QR code of the link another device can reach (the
tailnet name, else the first network address) so a phone can scan it.

On a machine signed in to Tailscale it also serves your tailnet (100.64.0.0/10)
and answers to the machine's tailnet name, printing a link for it; other
devices on the tailnet open that link. --local serves this machine only.

--allow opens it to devices on a network as well, instead of the tailnet: it
listens on this machine's addresses inside that network and prints a link for
each, and only devices on an allowed network may connect. A network is CIDR
(10.0.0.0/8) or an address whose trailing zeros stand for any (10.0.0.0).
A bare 0.0.0.0 or :: is refused; give 0.0.0.0/0 or ::/0 to allow every client.
Repeat --allow for several networks.

Use --save with --allow to save networks and install or update the login service.
Use --save without --allow to clear saved networks and remove the CLI-installed
login service if present.

--bind-url selects the HTTP listener, for example http://127.0.0.1:4317
or http://0.0.0.0:4317. A port in the URL takes precedence over --port.
--no-auth disables browser sign-in. Anyone who can reach the gateway and
passes any configured network filter can control the daemon.

--public-url names the origin a proxy in front serves this through
(https://albedo.example); the printed link and QR code carry it.
--tailnet-https points tailscale serve at this listener instead, which gives
the page an https origin on the machine's MagicDNS name, so notifications and
clipboard work. It needs HTTPS certificates turned on for the tailnet, refuses
a serve config that publishes anything else or uses Funnel, and removes its
handler when the server stops.

The client is read from web/dist in the albedo checkout, or from ALBEDO_WEB_DIST.`, Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		return runWeb(cmd, deps, opts)
	}}
	registerWebFlags(command, &opts)
	command.AddCommand(webInstall(deps), webUninstall(), webStatus())
	return command
}

func registerWebFlags(command *cobra.Command, opts *webRunOptions) {
	addWebGatewayFlags(command.Flags())
	command.Flags().IntVar(&opts.port, "port", 4317, "port to serve on; 0 picks a free one")
	command.Flags().BoolVar(&opts.noOpen, "no-open", false, "print the link without opening a browser")
	command.Flags().Bool("print-url", false, "print only the direct launch URL for this machine, without opening a browser")
	command.Flags().StringArrayVar(&opts.allow, "allow", nil, "serve devices on this network instead of the tailnet (CIDR, or 10.0.0.0 for 10.0.0.0/8); repeatable")
	command.Flags().BoolVar(&opts.local, "local", false, "serve this machine only, even on a tailnet")
	command.MarkFlagsMutuallyExclusive("local", "allow")
	command.Flags().BoolVar(&opts.save, "save", false, "with --allow, save networks and install or update the login service. Without --allow, clear saved networks and remove the CLI-installed service.")
	command.Flags().BoolVar(&opts.service, "service", false, "supervised web server")
	_ = command.Flags().MarkHidden("service")
	command.Flags().BoolVar(&opts.foreground, "foreground", false, "serve in this terminal until interrupted")
	command.Flags().BoolVar(&opts.serve, "serve", false, "background web server")
	_ = command.Flags().MarkHidden("serve")
	command.Flags().IntVar(&opts.replacePort, "replace-port", 0, "port a replacement takes for a bind URL's port 0")
	_ = command.Flags().MarkHidden("replace-port")
	command.Flags().BoolVar(&opts.stop, "stop", false, "stop the background web server")
	command.Flags().BoolVar(&opts.newLink, "new-link", false, "replace the sign-in link and sign browsers out")
	command.Flags().StringVar(&opts.publicURL, "public-url", "", "origin a proxy in front serves this through (https://host), for links and requests")
	command.Flags().BoolVar(&opts.tailnetHTTPS, "tailnet-https", false, "serve https on your tailnet through tailscale serve, printing its https link")
	command.MarkFlagsMutuallyExclusive("public-url", "tailnet-https")
	command.MarkFlagsMutuallyExclusive("local", "tailnet-https")
	command.MarkFlagsMutuallyExclusive("foreground", "serve", "stop")
	command.MarkFlagsMutuallyExclusive("stop", "new-link")
	command.MarkFlagsMutuallyExclusive("foreground", "new-link")
	command.MarkFlagsMutuallyExclusive("save", "foreground", "serve", "stop")
	for _, name := range []string{"stop", "save", "foreground", "serve"} {
		command.MarkFlagsMutuallyExclusive("print-url", name)
	}
}

func runWeb(cmd *cobra.Command, deps Dependencies, opts webRunOptions) error {
	dist := os.Getenv("ALBEDO_WEB_DIST")
	if dist == "" {
		dist = filepath.Join(deps.ProjectRoot, "web", "dist")
	}
	if opts.port < 0 || opts.port > 65535 || opts.replacePort < 0 || opts.replacePort > 65535 {
		return errors.New("port must be between 0 and 65535")
	}
	options := webui.Options{Port: opts.port, Allow: opts.allow, Local: opts.local, TailnetHTTPS: opts.tailnetHTTPS}
	if opts.publicURL != "" {
		public, err := webui.ParseOrigin(opts.publicURL)
		if err != nil {
			return err
		}
		options.Public = public.String()
	}
	if !opts.foreground && !opts.serve {
		return backgroundWeb(cmd, deps, options, opts.save, opts.stop, opts.newLink, opts.noOpen)
	}
	return serveWebForeground(cmd, deps, opts, options, dist)
}

func serveWebForeground(cmd *cobra.Command, deps Dependencies, opts webRunOptions, options webui.Options, dist string) error {
	options, err := resolveWebForegroundOptions(cmd, opts, options)
	if err != nil {
		return err
	}
	lock, lockErr := serverLock("web")
	if lockErr != nil {
		return lockErr
	}
	defer func() { _ = lock.Close() }()
	conn, options, err := connectWebGateway(cmd.Context(), deps, options)
	if err != nil {
		return err
	}
	access := webui.NewAccess()
	bind, addresses, names, tailnet, err := configureWebAccess(cmd, access, options)
	if err != nil {
		return err
	}
	listener, port, err := listenWebTCP(cmd.Context(), bind, options, opts.replacePort)
	if err != nil {
		return err
	}
	defer func() { _ = listener.Close() }()
	options.Port = port
	noAuth := webWithoutAuth(bind, options)
	server, err := webui.New(dist, conn, access, noAuth)
	if err != nil {
		return err
	}
	release, err := publishWebOrigin(cmd, server, tailnet, &options)
	if err != nil {
		return err
	}
	defer release()
	manifest := buildWebManifest(options, names, addresses, bind, noAuth, "", opts.serve, opts.service, dist)
	return runPublishedWebGateway(cmd, deps, listener, server, manifest, opts)
}

func resolveWebForegroundOptions(cmd *cobra.Command, opts webRunOptions, options webui.Options) (webui.Options, error) {
	// Detached and supervised children use the settings supplied by their launcher.
	selection, err := webGatewaySelection(cmd, !opts.serve && !opts.service)
	if err != nil {
		return webui.Options{}, err
	}
	selection.apply(&options)
	if err = validateWebListener(options); err != nil {
		return webui.Options{}, err
	}
	return options, nil
}

func connectWebGateway(ctx context.Context, deps Dependencies, options webui.Options) (*daemon.Connection, webui.Options, error) {
	conn, err := deps.Application.Connect(ctx)
	if err != nil {
		return nil, webui.Options{}, err
	}
	settings, err := daemon.GetSettings(ctx, conn)
	if err != nil {
		return nil, webui.Options{}, err
	}
	if len(options.Allow) == 0 && !options.Local {
		options.Allow = settings.UI.WebAllow
	}
	return conn, options, nil
}

func listenWebTCP(ctx context.Context, bind string, options webui.Options, replacePort int) (net.Listener, int, error) {
	listener, err := listenWeb(ctx, bind, options, replacePort)
	if err != nil {
		return nil, 0, err
	}
	tcpAddr, ok := listener.Addr().(*net.TCPAddr)
	if !ok {
		_ = listener.Close()
		return nil, 0, fmt.Errorf("unexpected listener address %T", listener.Addr())
	}
	return listener, tcpAddr.Port, nil
}

func runPublishedWebGateway(cmd *cobra.Command, deps Dependencies, listener net.Listener, server *webui.Server, manifest webui.Manifest, opts webRunOptions) error {
	// A proven stop request ends the gateway as SIGTERM would, where the
	// CLI cannot signal it through a PID-bound handle (stopGateway).
	ctx, shutdown := context.WithCancel(cmd.Context())
	defer shutdown()
	server.SetLinkOrigin(manifest.Origin)
	manifest.Secret = server.BindIdentity(manifest.PID, shutdown)
	cleanupManifest, err := publishWebManifest(manifest)
	if err != nil {
		return err
	}
	defer cleanupManifest()
	served := make(chan error, 1)
	go func() { served <- serveGateway(ctx, listener, server) }()
	// The links are printed once the gateway serves, since a link
	// carries the key only to an address that proves it reaches it.
	if !opts.serve && !opts.service {
		if err := printWebLinks(cmd, deps, server.Key(), manifest, opts.noOpen); err != nil {
			shutdown()
			serveErr := <-served
			_ = serveErr
			return err
		}
	}
	return <-served
}

func publishWebOrigin(cmd *cobra.Command, server *webui.Server, tailnet webui.Tailnet, options *webui.Options) (func(), error) {
	release := func() {}
	if options.TailnetHTTPS {
		claim, err := tailnet.ServeHTTPS(options.Port)
		if err != nil {
			return nil, err
		}
		origin, err := claim.Claim(cmd.Context())
		if err != nil {
			return nil, err
		}
		options.Public = origin.String()
		// Tailscale's handler outlives this process unless it is removed:
		// take it down on Ctrl-C, --stop and a failed start alike.
		release = func() { releaseTailnet(cmd, options.Port) }
	}
	if public := options.PublicOrigin(); public != nil {
		server.Publish(public)
	}
	return release, nil
}

func buildWebManifest(options webui.Options, names, addresses []string, bind string, noAuth bool, secret string, serve, service bool, dist string) webui.Manifest {
	host := bind
	if bind == "0.0.0.0" {
		host = "127.0.0.1"
	}
	mode := webui.LaunchForeground
	switch {
	case service:
		mode = webui.LaunchService
	case serve:
		mode = webui.LaunchDetached
	}
	manifest := webui.Manifest{
		Options: options, Names: names, Addresses: addresses, PID: os.Getpid(),
		URL: webui.HTTPOrigin(host, options.Port).String(), NoAuth: noAuth, Build: webui.RunningBuild(),
		Listen: bind, Secret: secret, Mode: mode, WebDist: absolutePath(dist),
	}
	manifest.Origin = manifest.LinkOrigin()
	return manifest
}

func publishWebManifest(manifest webui.Manifest) (func(), error) {
	manifestPath := webui.ManifestPath()
	existing, readErr := webui.ReadManifest(manifestPath)
	if readErr == nil && webui.ManifestAlive(existing) {
		return func() {}, nil
	}
	if err := webui.WriteManifest(manifestPath, manifest); err != nil {
		return nil, fmt.Errorf("cannot write web.json: %w", err)
	}
	return func() {
		if current, readErr := webui.ReadManifest(manifestPath); readErr == nil && current.PID == os.Getpid() {
			_ = os.Remove(manifestPath)
		}
	}, nil
}

// serveGateway serves handler on listener until ctx ends, then closes every
// connection, streams included.
func serveGateway(ctx context.Context, listener net.Listener, handler http.Handler) error {
	httpServer := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		<-ctx.Done()
		_ = httpServer.Close()
	}()
	if err := httpServer.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func addWebGatewayFlags(flags *pflag.FlagSet) {
	flags.String("bind-url", "", "HTTP listener URL (http://IPv4-address[:port] or http://localhost[:port])")
	flags.Bool("no-auth", false, "allow access without a browser sign-in key")
}

type webSelection struct{ config.WebGateway }

func webGatewaySelection(cmd *cobra.Command, useAmbient bool) (webSelection, error) {
	settings, err := config.ReadWebGateway(cmd.Flags(), useAmbient)
	if err != nil {
		return webSelection{}, err
	}
	if settings.BindURL != nil && *settings.BindURL != "" {
		bind, err := webui.ParseBindURL(*settings.BindURL)
		if err != nil {
			return webSelection{}, err
		}
		*settings.BindURL = bind.String()
	}
	return webSelection{settings}, nil
}

func (s webSelection) apply(options *webui.Options) {
	if s.BindURL != nil {
		options.BindURL = *s.BindURL
	}
	if s.NoAuth != nil {
		options.NoAuthOverride = s.NoAuth
	}
}

// webGatewayArgs starts every launched gateway's command line: no browser,
// its port, and its bind and sign-in overrides. Each launch mode adds its
// networks after these.
func webGatewayArgs(options webui.Options) []string {
	args := []string{"--no-open", "--port", strconv.Itoa(options.Port)}
	if options.BindURL != "" {
		args = append(args, "--bind-url="+options.BindURL)
	}
	if options.NoAuthOverride != nil {
		args = append(args, "--no-auth="+strconv.FormatBool(*options.NoAuthOverride))
	}
	return args
}

func webListenerFlagsChanged(cmd *cobra.Command) bool {
	for _, name := range []string{"local", "port", "allow", "public-url", "tailnet-https", "bind-url", "no-auth"} {
		if cmd.Flags().Changed(name) {
			return true
		}
	}
	return false
}

func installedWebOptions(unit loginservice.WebUnit) (webui.Options, error) {
	var options webui.Options
	flags := pflag.NewFlagSet("installed web gateway", pflag.ContinueOnError)
	flags.Bool("no-open", false, "")
	flags.IntVar(&options.Port, "port", 4317, "")
	flags.BoolVar(&options.Local, "local", !unit.Registered(), "")
	flags.StringArrayVar(&options.Allow, "allow", nil, "")
	flags.StringVar(&options.BindURL, "bind-url", "", "")
	noAuth := flags.Bool("no-auth", false, "")
	if err := flags.Parse(unit.SavedOptions); err != nil {
		return webui.Options{}, fmt.Errorf("read installed web gateway options: %w", err)
	}
	if flags.Changed("no-auth") {
		options.NoAuthOverride = noAuth
	}
	return options, nil
}

func webWithoutAuth(bind string, options webui.Options) bool {
	if options.NoAuthOverride != nil {
		return *options.NoAuthOverride
	}
	return net.ParseIP(bind).IsLoopback() && options.Public == "" && !options.TailnetHTTPS
}

func sameAuthOverride(a, b webui.Options) bool {
	if a.NoAuthOverride == nil || b.NoAuthOverride == nil {
		return a.NoAuthOverride == b.NoAuthOverride
	}
	return *a.NoAuthOverride == *b.NoAuthOverride
}

func explicitlyKeyless(options webui.Options) bool {
	return options.NoAuthOverride != nil && *options.NoAuthOverride
}

// limitInheritedNoAuth drops a no-auth choice carried over from a previous
// gateway when this command changes where the gateway listens or publishes and
// the result reaches past loopback, so the default (sign-in off loopback)
// applies. A --no-auth on this command line, in the environment or web.toml
// still wins, and an unchanged listener keeps what it was given.
func limitInheritedNoAuth(previous webui.Options, options *webui.Options, selection webSelection) {
	if selection.NoAuth != nil || !explicitlyKeyless(*options) || loopbackOnly(*options) || sameExposure(previous, *options) {
		return
	}
	options.NoAuthOverride = nil
}

// loopbackOnly reports whether options can only listen on loopback and publish
// nothing. A gateway without --local or a loopback bind URL may share to the
// tailnet or the daemon's saved networks when it starts.
func loopbackOnly(options webui.Options) bool {
	if options.Public != "" || options.TailnetHTTPS {
		return false
	}
	if bind := explicitBind(options); bind != nil {
		return net.ParseIP(bind.Hostname()).IsLoopback()
	}
	return options.Local && len(options.Allow) == 0
}

func sameExposure(a, b webui.Options) bool {
	return a.BindURL == b.BindURL && a.Local == b.Local && a.SameAllow(b) &&
		a.Public == b.Public && a.TailnetHTTPS == b.TailnetHTTPS
}

// The caller canonicalizes BindURL when reading settings. Keep the URL's
// requested port in the manifest while Options.Port records the actual port.
func explicitBind(options webui.Options) *url.URL {
	bind, _ := webui.ParseBindURL(options.BindURL)
	return bind
}

func listenPort(options webui.Options) int {
	if bind := explicitBind(options); bind != nil && bind.Port() != "" {
		port, _ := strconv.Atoi(bind.Port())
		return port
	}
	return options.Port
}

func validateWebListener(options webui.Options) error {
	bind := explicitBind(options)
	if bind == nil {
		return nil
	}
	host := bind.Hostname()
	if options.Local && !net.ParseIP(host).IsLoopback() {
		return errors.New("--local requires a loopback web bind URL")
	}
	if options.TailnetHTTPS && host != "0.0.0.0" && host != "127.0.0.1" {
		return errors.New("--tailnet-https requires a listener on 127.0.0.1 or 0.0.0.0")
	}
	return nil
}

func configureWebAccess(cmd *cobra.Command, access *webui.Access, options webui.Options) (string, []string, []string, webui.Tailnet, error) {
	networks, err := parseAllowedNetworks(options.Allow)
	if err != nil {
		return "", nil, nil, webui.Tailnet{}, err
	}
	bind := "127.0.0.1"
	explicit := explicitBind(options)
	if explicit != nil {
		bind = explicit.Hostname()
	}
	explicitLoopback := explicit != nil && net.ParseIP(bind).IsLoopback()
	tailnet, onTailnet := detectWebTailnet(cmd.Context(), options, explicitLoopback)
	if explicitLoopback {
		access.Answer(bind)
		return bind, nil, nil, tailnet, nil
	}
	implicit := explicit == nil && len(networks) == 0 && onTailnet
	if implicit {
		networks = []*net.IPNet{webui.TailscaleNetwork}
	}
	addresses, err := resolveWebListenAddresses(bind, explicit, networks)
	if err != nil {
		return "", nil, nil, tailnet, err
	}
	addresses, err = applyWebAccessFilters(access, addresses, networks, implicit, options.Allow)
	if err != nil {
		return "", nil, nil, tailnet, err
	}
	if explicit == nil && len(addresses) > 0 {
		bind = "0.0.0.0"
	}
	names := applyWebTailnetNames(access, addresses, tailnet, onTailnet)
	return bind, addresses, names, tailnet, nil
}

func parseAllowedNetworks(allow []string) ([]*net.IPNet, error) {
	var networks []*net.IPNet
	for _, value := range allow {
		network, err := webui.ParseNetwork(value)
		if err != nil {
			return nil, err
		}
		networks = append(networks, network)
	}
	return networks, nil
}

func detectWebTailnet(ctx context.Context, options webui.Options, explicitLoopback bool) (webui.Tailnet, bool) {
	if options.Local || (explicitLoopback && !options.TailnetHTTPS) {
		return webui.Tailnet{}, false
	}
	return webui.CurrentTailnet(ctx)
}

func resolveWebListenAddresses(bind string, explicit *url.URL, networks []*net.IPNet) ([]string, error) {
	switch {
	case bind == "0.0.0.0" || explicit == nil && len(networks) != 0:
		machine, err := webui.NetworkAddresses()
		if err != nil {
			return nil, fmt.Errorf("cannot list this machine's network addresses: %w", err)
		}
		return machine, nil
	case explicit != nil:
		return []string{bind}, nil
	default:
		return nil, nil
	}
}

func applyWebAccessFilters(access *webui.Access, addresses []string, networks []*net.IPNet, implicit bool, allow []string) ([]string, error) {
	if len(networks) == 0 {
		access.Answer(addresses...)
		return addresses, nil
	}
	shared := access.Share(networks, addresses)
	if len(shared) == 0 && !implicit {
		return nil, fmt.Errorf("the web listener has no address in %s", strings.Join(allow, ", "))
	}
	return shared, nil
}

func applyWebTailnetNames(access *webui.Access, addresses []string, tailnet webui.Tailnet, onTailnet bool) []string {
	if !onTailnet {
		return nil
	}
	if !slices.ContainsFunc(addresses, func(address string) bool {
		return webui.TailscaleNetwork.Contains(net.ParseIP(address))
	}) {
		return nil
	}
	access.Answer(tailnet.Names...)
	return tailnet.Names
}

// listenWeb opens the gateway's listener. replacePort is the port a
// replacement takes in place of a bind URL's port 0 (replacementPort), and 0
// for any other start.
func listenWeb(ctx context.Context, bind string, options webui.Options, replacePort int) (net.Listener, error) {
	port := listenPort(options)
	if port == 0 && explicitBind(options) != nil {
		port = replacePort
	}
	var listenConfig net.ListenConfig
	// On systems that allow a wildcard and loopback socket on the same port,
	// the old loopback socket would shadow the new listener.
	if bind == "0.0.0.0" && port != 0 {
		probe, err := listenConfig.Listen(ctx, "tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
		if err != nil {
			return nil, fmt.Errorf("cannot listen on 127.0.0.1:%d, is another albedo web running? (use --port or --bind-url to pick another): %w", port, err)
		}
		_ = probe.Close()
	}
	network := "tcp"
	if options.BindURL != "" {
		network = "tcp4"
	}
	listener, err := listenConfig.Listen(ctx, network, net.JoinHostPort(bind, strconv.Itoa(port)))
	if err != nil {
		return nil, fmt.Errorf("cannot listen on %s:%d: %w", bind, port, err)
	}
	return listener, nil
}
