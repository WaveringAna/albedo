package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/webui"
	"albedo/cli/internal/webui/proxyserver"

	"github.com/spf13/cobra"
)

type proxyRunOptions struct {
	port         int
	allow        []string
	publicURL    string
	quiet        bool
	newKey       bool
	tailnetHTTPS bool
	foreground   bool
	serve        bool
	stopServer   bool
	save         bool
	service      bool
	maxBody      int64
}

func newProxy(deps Dependencies) *cobra.Command {
	var opts proxyRunOptions
	command := &cobra.Command{Use: "proxy", Short: "serve your model providers through an OpenAI-compatible endpoint", Args: cobra.NoArgs, Long: `Serve the enabled proxy extension in the background; --stop stops it.
Use --foreground to serve in this terminal until Ctrl-C.
The daemon is found or started as for the terminal client. Keep the printed API key private.
Anyone with the key can use your model providers and start any ACP agents you share.

It serves this machine only unless --allow opens a network (same syntax as
albedo web). --allow 100.64.0.0/10 shares your tailnet; --tailnet-https also
publishes it through tailscale serve. --public-url names an existing reverse
proxy's origin.

Use --save with --allow to save networks and install or update the login service.
Use --save without --allow to clear saved networks and remove the CLI-installed
login service if present.

Request bodies of any size are forwarded unless --max-request-bytes sets a
limit; --save keeps it for the login service.`, RunE: func(cmd *cobra.Command, _ []string) error {
		return runProxy(cmd, deps, opts)
	}}
	command.Flags().BoolVar(&opts.service, "service", false, "supervised proxy server")
	_ = command.Flags().MarkHidden("service")
	command.Flags().BoolVar(&opts.foreground, "foreground", false, "serve in this terminal until interrupted")
	command.Flags().BoolVar(&opts.serve, "serve", false, "background proxy server")
	_ = command.Flags().MarkHidden("serve")
	command.Flags().BoolVar(&opts.stopServer, "stop", false, "stop the background proxy server")
	command.MarkFlagsMutuallyExclusive("foreground", "serve", "stop")
	command.Flags().IntVar(&opts.port, "port", 4318, "port to serve on; 0 picks a free one")
	command.Flags().StringArrayVar(&opts.allow, "allow", nil, "serve devices on this network (CIDR, or 10.0.0.0 for 10.0.0.0/8); repeatable")
	command.Flags().BoolVar(&opts.save, "save", false, "with --allow, save networks and install or update the login service. Without --allow, clear saved networks and remove the CLI-installed service.")
	command.Flags().StringVar(&opts.publicURL, "public-url", "", "origin a proxy in front serves this through (https://host), for links and requests")
	command.Flags().BoolVar(&opts.tailnetHTTPS, "tailnet-https", false, "serve https on your tailnet through tailscale serve, printing its https link")
	command.MarkFlagsMutuallyExclusive("public-url", "tailnet-https")
	command.Flags().BoolVar(&opts.quiet, "quiet", false, "omit per-request logs")
	command.Flags().Int64Var(&opts.maxBody, "max-request-bytes", 0, "refuse request bodies over this many bytes with 413; 0 forwards any size")
	command.Flags().BoolVar(&opts.newKey, "new-key", false, "replace the proxy API key, revoking the previous key")
	command.MarkFlagsMutuallyExclusive("stop", "new-key")
	command.MarkFlagsMutuallyExclusive("save", "foreground", "serve", "stop")
	return command
}

func runProxy(cmd *cobra.Command, deps Dependencies, opts proxyRunOptions) error {
	if opts.port < 0 || opts.port > 65535 {
		return errors.New("port must be between 0 and 65535")
	}
	if opts.maxBody < 0 {
		return errors.New("max-request-bytes must be 0 or more")
	}
	live, err := newListenerConfig(opts.port, opts.allow, opts.publicURL, opts.tailnetHTTPS)
	if err != nil {
		return err
	}
	if !opts.foreground && !opts.serve {
		return backgroundProxy(cmd, deps, live, proxyServing{quiet: opts.quiet, maxBody: opts.maxBody}, opts.newKey, opts.stopServer, opts.save)
	}
	return serveProxyForeground(cmd, deps, opts, live)
}

func serveProxyForeground(cmd *cobra.Command, deps Dependencies, opts proxyRunOptions, live listenerConfig) error {
	lock, lockErr := serverLock("proxy")
	if lockErr != nil {
		return lockErr
	}
	defer func() { _ = lock.Close() }()
	if current, err := readProxyManifest(); err == nil && webui.ManifestAliveContext(cmd.Context(), current.Manifest) {
		return errors.New("albedo proxy is already running; run albedo proxy --stop first")
	}
	prepared, err := deps.Application.PrepareProxy(cmd.Context())
	if err != nil {
		return err
	}
	if !prepared.Enabled {
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "The proxy extension is off. Open /extensions in the terminal client and enable the proxy extension, then run albedo proxy again.")
		return err
	}
	if len(live.flags.Allow) == 0 {
		settings, readErr := daemon.GetSettings(cmd.Context(), prepared.Connection)
		if readErr != nil {
			return readErr
		}
		if err = live.setNetworks(settings.UI.ProxyAllow); err != nil {
			return err
		}
	}
	key, err := proxyserver.LoadKey(opts.newKey)
	if err != nil {
		return err
	}
	logs, closeLogs, err := openProxyLogs(cmd, opts)
	if err != nil {
		return err
	}
	defer closeLogs()
	server := proxyserver.New(prepared.Connection, logs, opts.maxBody)
	bind, addresses, names, tailnet, err := live.configureAccess(cmd.Context(), server.Access, false)
	if err != nil {
		return err
	}
	listener, port, err := live.listenTCP(cmd.Context(), bind, 0, "proxy")
	if err != nil {
		return err
	}
	defer func() { _ = listener.Close() }()
	live.flags.Port = port
	release, err := live.publish(cmd, server.Access, tailnet)
	if err != nil {
		return err
	}
	defer release()
	manifest := proxyManifest{
		Options: live.flags, Names: names, Addresses: addresses, PID: os.Getpid(), URL: webui.Loopback(port).String(),
		Started: time.Now().UTC(), Quiet: opts.quiet, MaxBody: opts.maxBody, Providers: prepared.Providers, Unavailable: prepared.Unavailable,
	}
	return runPublishedProxy(cmd, listener, server, key, manifest, opts)
}

func runPublishedProxy(cmd *cobra.Command, listener net.Listener, server *proxyserver.Server, key string, manifest proxyManifest, opts proxyRunOptions) error {
	// A proven stop request ends the proxy as SIGTERM would, where a
	// later albedo proxy --stop cannot hold its process by a handle.
	requested, requestStop := context.WithCancel(cmd.Context())
	defer requestStop()
	identity := &webui.Identity{Secret: webui.NewGatewaySecret(), PID: os.Getpid(), Stop: requestStop}
	manifest.Secret = identity.Secret
	if err := writeProxyManifest(manifest); err != nil {
		return err
	}
	defer removeOwnProxyManifest()
	if !opts.serve && !opts.service {
		printProxySummary(cmd.OutOrStdout(), key, manifest)
		_, _ = fmt.Fprintln(cmd.OutOrStdout(), "\nserving until ctrl-c")
	}
	return serveProxyHTTP(requested, listener, identity, server)
}

func openProxyLogs(cmd *cobra.Command, opts proxyRunOptions) (io.Writer, func(), error) {
	if opts.quiet {
		return nil, func() {}, nil
	}
	if !opts.serve && !opts.service {
		return cmd.ErrOrStderr(), func() {}, nil
	}
	output, err := proxyserver.OpenLog()
	if err != nil {
		return nil, nil, err
	}
	return output, func() { _ = output.Close() }, nil
}

func removeOwnProxyManifest() {
	if current, err := readProxyManifest(); err == nil && current.PID == os.Getpid() {
		_ = os.Remove(proxyManifestPath())
	}
}

func serveProxyHTTP(requested context.Context, listener net.Listener, identity *webui.Identity, server *proxyserver.Server) error {
	ctx, stop := signal.NotifyContext(requested, os.Interrupt, syscall.SIGTERM)
	defer stop()
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == webui.IdentityPath {
			identity.ServeHTTP(w, r)
			return
		}
		server.ServeHTTP(w, r)
	})
	httpServer := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second}
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.WithoutCancel(requested), 5*time.Second)
		defer cancel()
		if httpServer.Shutdown(shutdown) != nil {
			_ = httpServer.Close()
		}
	}()
	err := httpServer.Serve(listener)
	stop()
	<-finished
	if !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

type proxyManifest struct {
	webui.Manifest

	Started     time.Time           `json:"started"`
	Quiet       bool                `json:"quiet,omitempty"`
	MaxBody     int64               `json:"max_request_bytes,omitempty"`
	Providers   []app.ProxyProvider `json:"providers"`
	Unavailable []string            `json:"unavailable,omitempty"`
}

// errUnprovenProxy is a recorded proxy that did not prove it wrote
// proxy.json, so this command signals nothing.
var errUnprovenProxy = errors.New("albedo proxy cannot prove that the process in proxy.json is its server, so it was not stopped; stop it from its terminal or service manager")

// recordedProxy is the proxy recorded in proxy.json. It proves itself the way
// the web gateway does, and runs from the albedo executable.
var recordedProxy = recordedServer{name: "albedo proxy", owned: func(m webui.Manifest) bool {
	return webui.ProveGateway(m) && processRunsImage(m.PID, func(target string) bool {
		return strings.Contains(filepath.Base(target), "albedo")
	})
}, refuse: func(webui.Manifest) error { return errUnprovenProxy }}

func proxyManifestPath() string { return filepath.Join(config.HomeDir(), "proxy.json") }

func readProxyManifest() (proxyManifest, error) {
	data, err := os.ReadFile(proxyManifestPath())
	if err != nil {
		return proxyManifest{}, err
	}
	var manifest proxyManifest
	err = json.Unmarshal(data, &manifest)
	return manifest, err
}

func writeProxyManifest(manifest proxyManifest) error {
	data, err := json.Marshal(manifest)
	if err != nil {
		return err
	}
	file, err := os.CreateTemp(config.HomeDir(), ".proxy.json-*")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(file.Name()) }()
	_, err = file.Write(data)
	if err = errors.Join(err, file.Close()); err != nil {
		return err
	}
	return os.Rename(file.Name(), proxyManifestPath())
}

// proxyServing is how a proxy server answers requests, saved with its
// listening options.
type proxyServing struct {
	quiet   bool
	maxBody int64
}

// args are the flags that serve the same way.
func (s proxyServing) args() []string {
	var args []string
	if s.quiet {
		args = append(args, "--quiet")
	}
	if s.maxBody > 0 {
		args = append(args, "--max-request-bytes", strconv.FormatInt(s.maxBody, 10))
	}
	return args
}

func backgroundProxy(cmd *cobra.Command, deps Dependencies, live listenerConfig, serving proxyServing, rotate, stop, save bool) error {
	if err := os.MkdirAll(config.HomeDir(), 0o700); err != nil {
		return err
	}
	if handled, err := maybeManagedProxy(cmd, deps, live.flags, serving, rotate, stop, save); handled {
		return err
	}
	manifest, readErr := readProxyManifest()
	alive := readErr == nil && webui.ManifestAliveContext(cmd.Context(), manifest.Manifest)
	out := cmd.OutOrStdout()
	if stop {
		return stopBackgroundProxy(cmd, manifest, alive)
	}
	if alive && proxyFlagsDiffer(cmd, live, serving, manifest) {
		return errors.New("albedo proxy is already serving with different options; run albedo proxy --stop first")
	}
	prepared, err := deps.Application.PrepareProxy(cmd.Context())
	if err != nil {
		return err
	}
	if !prepared.Enabled {
		_, err = fmt.Fprintln(out, "The proxy extension is off. Open /extensions in the terminal client and enable the proxy extension, then run albedo proxy again.")
		return err
	}
	key, err := proxyserver.LoadKey(rotate)
	if err != nil {
		return err
	}
	if !alive {
		manifest, err = startBackgroundProxy(cmd, live.flags, serving)
		if err != nil {
			return err
		}
		_, _ = fmt.Fprintf(out, "Albedo proxy is running in the background on %s/v1.\n", manifest.URL)
	} else {
		_, _ = fmt.Fprintf(out, "Albedo proxy has been running since %s on %s/v1.\n", proxyStarted(manifest.Started), manifest.URL)
	}
	_, _ = fmt.Fprint(out, "To stop it, run albedo proxy --stop.\n\n")
	manifest.Providers, manifest.Unavailable = prepared.Providers, prepared.Unavailable
	printProxySummary(out, key, manifest)
	return nil
}

func maybeManagedProxy(cmd *cobra.Command, deps Dependencies, options webui.Options, serving proxyServing, rotate, stop, save bool) (bool, error) {
	service, serviceErr := userLoginService("proxy")
	if serviceErr != nil {
		if save {
			return true, serviceErr
		}
		return false, nil
	}
	installed, err := service.Installed()
	if err != nil {
		return true, err
	}
	if !save && !installed {
		return false, nil
	}
	return true, managedProxy(cmd, deps, service, options, serving, rotate, stop, save, installed)
}

func stopBackgroundProxy(cmd *cobra.Command, manifest proxyManifest, alive bool) error {
	out := cmd.OutOrStdout()
	if !alive {
		if manifest.TailnetHTTPS {
			releaseTailnet(cmd, manifest.Port)
		}
		_, err := fmt.Fprintln(out, "Albedo proxy is not running.")
		return err
	}
	if exited, err := recordedProxy.stop(cmd.Context(), manifest.Manifest); !exited {
		return err
	} else if err != nil {
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), err)
	}
	_, err := fmt.Fprintf(out, "Stopped Albedo proxy on %s/v1.\n", manifest.URL)
	return err
}

func proxyFlagsDiffer(cmd *cobra.Command, live listenerConfig, serving proxyServing, manifest proxyManifest) bool {
	return cmd.Flags().Changed("port") && live.flags.Port != manifest.Port ||
		cmd.Flags().Changed("allow") && !manifest.AllowsNetworks(live.networks) ||
		cmd.Flags().Changed("public-url") && live.flags.Public != manifest.Public ||
		cmd.Flags().Changed("tailnet-https") && live.flags.TailnetHTTPS != manifest.TailnetHTTPS ||
		cmd.Flags().Changed("quiet") && serving.quiet != manifest.Quiet ||
		cmd.Flags().Changed("max-request-bytes") && serving.maxBody != manifest.MaxBody
}

func startBackgroundProxy(cmd *cobra.Command, options webui.Options, serving proxyServing) (proxyManifest, error) {
	args := []string{"proxy", "--serve", "--port", strconv.Itoa(options.Port)}
	for _, network := range options.Allow {
		args = append(args, "--allow", network)
	}
	args = append(args, serving.args()...)
	if options.TailnetHTTPS {
		args = append(args, "--tailnet-https")
	} else if options.Public != "" {
		args = append(args, "--public-url", options.Public)
	}
	var manifest proxyManifest
	err := startDetached(cmd.Context(), args, filepath.Join(config.HomeDir(), "proxy.log"), func(pid int) bool {
		manifest, _ = readProxyManifest()
		return manifest.PID == pid && webui.ManifestAlive(manifest.Manifest)
	})
	return manifest, err
}

func proxyStarted(started time.Time) string {
	local, now := started.Local(), time.Now()
	layout := "3:04 pm"
	if local.Year() != now.Year() {
		layout = "2 Jan 2006 at 3:04 pm"
	} else if local.YearDay() != now.YearDay() {
		layout = "2 Jan at 3:04 pm"
	}
	return strings.ToLower(local.Format(layout))
}

func printProxySummary(out io.Writer, key string, manifest proxyManifest) {
	_, _ = fmt.Fprintf(out, "Base URL: %s/v1\n", manifest.URL)
	for _, address := range append(manifest.Names, manifest.Addresses...) {
		_, _ = fmt.Fprintf(out, "          http://%s/v1\n", net.JoinHostPort(address, strconv.Itoa(manifest.Port)))
	}
	if manifest.Public != "" {
		_, _ = fmt.Fprintf(out, "          %s/v1\n", manifest.Public)
	}
	_, _ = fmt.Fprintf(out, "API key:  %s\n\nProviders:\n", key)
	for _, provider := range manifest.Providers {
		name := provider.Name
		if name == "openai" {
			name = "openai-compatible"
		}
		unit := "models"
		if len(provider.Models) == 1 {
			unit = "model"
		}
		_, _ = fmt.Fprintf(out, "  %s: %d %s\n", name, len(provider.Models), unit)
		if len(provider.Models) > 0 {
			label := ""
			if len(provider.Models) > 3 {
				label = "Examples: "
			}
			_, _ = fmt.Fprintf(out, "    %s%s\n", label, strings.Join(provider.Models[:min(3, len(provider.Models))], ", "))
		}
	}
	if len(manifest.Providers) == 0 {
		_, _ = fmt.Fprintln(out, "  none configured; run albedo login to add one")
	}
	for _, profile := range manifest.Unavailable {
		_, _ = fmt.Fprintf(out, "  %s: unavailable (check its provider settings)\n", profile)
	}
}

func managedProxy(cmd *cobra.Command, deps Dependencies, service loginService, options webui.Options, serving proxyServing, rotate, stop, save, installed bool) error {
	ctx, out := cmd.Context(), cmd.OutOrStdout()
	if stop {
		if err := service.Stop(ctx); err != nil {
			return err
		}
		_, _ = fmt.Fprintln(out, "Stopped Albedo proxy. Its login service can start it again. To remove the service and clear saved networks, run albedo proxy --save without --allow.")
		return nil
	}
	if err := validateManagedProxyFlags(cmd, options, save, installed); err != nil {
		return err
	}
	manifest, readErr := readProxyManifest()
	alive := readErr == nil && webui.ManifestAliveContext(ctx, manifest.Manifest)
	prepared, err := deps.Application.PrepareProxy(ctx)
	if err != nil {
		return err
	}
	forgetting := save && len(options.Allow) == 0
	if !prepared.Enabled && !forgetting {
		_, _ = fmt.Fprintln(out, "The proxy extension is off. Open /extensions in the terminal client and enable the proxy extension, then run albedo proxy again.")
		return nil
	}
	if save {
		if err = saveProxyServiceConfig(ctx, prepared.Connection, service, options.Allow, manifest, alive, installed); err != nil {
			return err
		}
		if forgetting {
			_, _ = fmt.Fprintln(out, "Cleared the saved proxy networks.")
			return nil
		}
	}
	key, err := proxyserver.LoadKey(rotate)
	if err != nil {
		return err
	}
	if err = startManagedProxyService(ctx, service, options.Port, serving, save); err != nil {
		return err
	}
	manifest, err = waitForProxyManifest(ctx)
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintln(out, "Albedo proxy is running through its login service.")
	_, _ = fmt.Fprint(out, loginservice.LingerNote(ctx))
	_, _ = fmt.Fprint(out, "To stop it, run albedo proxy --stop.\n\n")
	manifest.Providers, manifest.Unavailable = prepared.Providers, prepared.Unavailable
	printProxySummary(out, key, manifest)
	return nil
}

func validateManagedProxyFlags(cmd *cobra.Command, options webui.Options, save, installed bool) error {
	if installed && !save {
		if cmd.Flags().Changed("allow") || cmd.Flags().Changed("port") || cmd.Flags().Changed("quiet") || cmd.Flags().Changed("max-request-bytes") || cmd.Flags().Changed("public-url") || cmd.Flags().Changed("tailnet-https") {
			return errors.New("albedo proxy has a login service; use --save to change its networks or port, or albedo proxy --save to forget it")
		}
	}
	if save && (options.Public != "" || options.TailnetHTTPS) {
		return errors.New("the proxy login service does not save --public-url or --tailnet-https")
	}
	return nil
}

func saveProxyServiceConfig(ctx context.Context, conn *daemon.Connection, service loginService, allow []string, manifest proxyManifest, alive, installed bool) error {
	settings, settingsErr := daemon.GetSettings(ctx, conn)
	if settingsErr != nil {
		return settingsErr
	}
	if _, err := daemon.PatchUI(ctx, conn, settings.UI.ETag, protocol.UISettingsPatch{ProxyAllow: protocol.SetPatch(append([]string{}, allow...))}); err != nil {
		return fmt.Errorf("cannot save the allowed networks: %w", err)
	}
	if installed {
		return service.Remove(ctx)
	}
	if alive {
		if exited, err := recordedProxy.stop(ctx, manifest.Manifest); !exited {
			return err
		}
	}
	return nil
}

func startManagedProxyService(ctx context.Context, service loginService, port int, serving proxyServing, save bool) error {
	if !save {
		return service.Start(ctx)
	}
	return service.Install(ctx, append([]string{"--port", strconv.Itoa(port)}, serving.args()...)...)
}

func waitForProxyManifest(ctx context.Context) (proxyManifest, error) {
	ctx, cancel := context.WithTimeout(ctx, webGrace)
	defer cancel()
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for {
		manifest, err := readProxyManifest()
		if err == nil && webui.ManifestAliveContext(ctx, manifest.Manifest) {
			return manifest, nil
		}
		select {
		case <-ctx.Done():
			return proxyManifest{}, fmt.Errorf("proxy login service did not start (check %s): %w", filepath.Join(config.HomeDir(), "proxy.log"), ctx.Err())
		case <-ticker.C:
		}
	}
}
