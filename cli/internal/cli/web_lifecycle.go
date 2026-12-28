package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
)

func webInstall(deps Dependencies) *cobra.Command {
	var port int
	var allow []string
	cmd := &cobra.Command{Use: "install", Short: "install or refresh the web login service", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		return runWebInstall(cmd, deps, port, allow)
	}}
	addWebGatewayFlags(cmd.Flags())
	cmd.Flags().Bool("local", false, "serve loopback only")
	cmd.Flags().IntVar(&port, "port", 4317, "port to serve on; 0 picks a free one")
	cmd.Flags().StringArrayVar(&allow, "allow", nil, "allow a network; default is loopback only")
	cmd.MarkFlagsMutuallyExclusive("local", "allow")
	return cmd
}

func runWebInstall(cmd *cobra.Command, deps Dependencies, port int, allow []string) error {
	if port < 0 || port > 65535 {
		return errors.New("port must be between 0 and 65535")
	}
	lock, err := serverLock("web-control")
	if err != nil {
		return err
	}
	defer func() { _ = lock.Close() }()
	unit, err := loginservice.FindWebForControl(cmd.Context(), config.HomeDir())
	if err != nil {
		return err
	}
	if unit.Declared {
		return externalWebServiceError(unit)
	}
	if os.Getenv("APPIMAGE") != "" {
		return errors.New("install the packaged web gateway before registering a login service")
	}
	previous, options, err := resolveInstallWebOptions(cmd, unit, port, allow)
	if err != nil {
		return err
	}
	args := serviceArgs(options)
	needsInstall, err := unit.NeedsInstall(cmd.Context())
	if err != nil {
		return err
	}
	if !needsInstall {
		return refreshWebService(cmd, unit, previous, options, args, deps.ProjectRoot)
	}
	return installNewWebService(cmd, unit, args)
}

func resolveInstallWebOptions(cmd *cobra.Command, unit loginservice.WebUnit, port int, allow []string) (webui.Options, webui.Options, error) {
	options, err := installedWebOptions(unit)
	if err != nil {
		return webui.Options{}, webui.Options{}, err
	}
	previous := options
	if cmd.Flags().Changed("port") {
		options.Port = port
	}
	selection, err := webGatewaySelection(cmd, true)
	if err != nil {
		return webui.Options{}, webui.Options{}, err
	}
	selection.apply(&options)
	switch {
	case cmd.Flags().Changed("local"):
		options.Local, _ = cmd.Flags().GetBool("local")
		if options.Local {
			options.Allow = nil
		}
	case cmd.Flags().Changed("allow"):
		options.Allow = allow
		options.Local = false
	case selection.BindURL != nil && options.BindURL != "":
		options.Local = false
	}
	limitInheritedNoAuth(previous, &options, selection)
	// A gateway this service runs now shows what the saved options
	// actually reached.
	if manifest, readErr := webui.ReadManifest(webui.ManifestPath()); readErr == nil && webui.ManifestAliveContext(cmd.Context(), manifest) {
		limitRecordedNoAuth(manifest, &options, selection)
	}
	for _, network := range options.Allow {
		if _, err = webui.ParseNetwork(network); err != nil {
			return webui.Options{}, webui.Options{}, err
		}
	}
	if err = validateWebListener(options); err != nil {
		return webui.Options{}, webui.Options{}, err
	}
	return previous, options, nil
}

func refreshWebService(cmd *cobra.Command, unit loginservice.WebUnit, previous, options webui.Options, args []string, projectRoot string) error {
	if err := unit.Refresh(cmd.Context(), args...); err != nil {
		return err
	}
	refreshed, err := loginservice.FindWeb(config.HomeDir())
	if err != nil {
		return err
	}
	// Compare with the gateway that is serving as well as with the
	// old definition: a refresh whose restart failed has already
	// saved the new one. The refreshed definition starts this
	// installation, so a gateway from another build, or one serving
	// other web files, restarts too.
	dist := serviceWebDist(refreshed, projectRoot)
	manifest, readErr := webui.ReadManifest(webui.ManifestPath())
	upgrade := staleGateway(manifest, dist)
	changed := !previous.SameAllow(options) || gatewayDiffers(options, previous) || gatewayDiffers(options, manifest.Options) || upgrade
	if readErr == nil && webui.ManifestAliveContext(cmd.Context(), manifest) && changed {
		replacement, restartErr := restartService(cmd.Context(), unit)
		if restartErr != nil {
			return restartErr
		}
		if replacement.PID == manifest.PID || gatewayDiffers(options, replacement.Options) {
			return fmt.Errorf("%s is not serving the refreshed settings; run albedo web install again", unit.Name())
		}
		if upgrade {
			if err = checkUpgraded(replacement, dist, serviceByHand(unit)); err != nil {
				return err
			}
		}
	}
	_, err = fmt.Fprintln(cmd.OutOrStdout(), "refreshed", unit.Name())
	return err
}

func installNewWebService(cmd *cobra.Command, unit loginservice.WebUnit, args []string) error {
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if !unit.Registered() && err == nil && webui.ManifestAliveContext(cmd.Context(), manifest) {
		if manifest.Mode != webui.LaunchDetached || !gatewayOwned(manifest) {
			return handStop(errRunningGateway, manifest)
		}
		return fmt.Errorf("%w; run albedo web --stop first", errRunningGateway)
	}
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err = unit.Install(cmd.Context(), args...); err != nil {
		return err
	}
	if _, err = waitWebManifest(cmd.Context()); err != nil {
		return err
	}
	_, err = fmt.Fprintln(cmd.OutOrStdout(), "installed", unit.Name())
	return err
}

// serviceWebDist is the web files directory a CLI service's gateway serves,
// chosen as the gateway chooses it (newWeb): ALBEDO_WEB_DIST from the
// definition; else the one a Nix package wrapper sets at launch, which this
// process got from the same wrapper, since the definition starts this
// installation; else web/dist under the saved ALBEDO_ROOT or this process's
// project root.
func serviceWebDist(unit loginservice.WebUnit, projectRoot string) string {
	if dist := unit.Saved("ALBEDO_WEB_DIST"); dist != "" {
		return absolutePath(dist)
	}
	if dist := os.Getenv("ALBEDO_WEB_DIST"); strings.HasPrefix(dist, "/nix/store/") {
		return dist
	}
	if root := unit.Saved("ALBEDO_ROOT"); root != "" {
		projectRoot = root
	}
	return absolutePath(filepath.Join(projectRoot, "web", "dist"))
}

// errRunningGateway is a gateway outside the service that would hold the
// service's listener.
var errRunningGateway = errors.New("a gateway is already running, so its service cannot be installed")

// gatewayDiffers reports whether a gateway with the running options listens or
// signs in differently from the requested ones. A request with neither --local
// nor --allow leaves the networks to the daemon's saved ones, which the
// gateway reads when it starts. A requested port of 0 accepts whatever port the
// gateway took.
func gatewayDiffers(requested, running webui.Options) bool {
	daemonNetworks := !requested.Local && len(requested.Allow) == 0
	port := listenPort(requested)
	return requested.BindURL != running.BindURL || !sameAuthOverride(requested, running) ||
		port != 0 && port != listenPort(running) ||
		requested.Local != running.Local || !daemonNetworks && !requested.SameAllow(running)
}

func webUninstall() *cobra.Command {
	return &cobra.Command{Use: "uninstall", Short: "stop and remove the web login service", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		lock, err := serverLock("web-control")
		if err != nil {
			return err
		}
		defer func() { _ = lock.Close() }()
		unit, err := loginservice.FindWebForControl(cmd.Context(), config.HomeDir())
		if err != nil {
			return err
		}
		if unit.Declared {
			return externalWebServiceError(unit)
		}
		if unit.Registered() {
			if err = unit.Remove(cmd.Context()); err != nil {
				return err
			}
		}
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "web login service is uninstalled")
		return err
	}}
}

type webStatusReport struct {
	Service string `json:"service"`
	State   string `json:"state,omitempty"`
	Unit    string `json:"unit"`
	URL     string `json:"url,omitempty"`
	PID     int    `json:"pid,omitempty"`
}

func webStatus() *cobra.Command {
	var jsonOutput bool
	cmd := &cobra.Command{Use: "status", Short: "show web server and login service status", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		return runWebStatus(cmd, jsonOutput)
	}}
	cmd.Flags().BoolVar(&jsonOutput, "json", false, "print structured status")
	return cmd
}

func runWebStatus(cmd *cobra.Command, jsonOutput bool) error {
	status, err := collectWebStatus(cmd.Context())
	if err != nil {
		return err
	}
	if jsonOutput {
		return writeJSON(cmd.OutOrStdout(), status, false)
	}
	_, err = fmt.Fprint(cmd.OutOrStdout(), formatWebStatus(status))
	return err
}

func collectWebStatus(ctx context.Context) (webStatusReport, error) {
	unit, err := loginservice.FindWeb(config.HomeDir())
	if err != nil {
		return webStatusReport{}, err
	}
	status := webStatusReport{Service: "not installed", Unit: unit.Name()}
	if unit.Registered() {
		status.Service = "installed"
		status.State, err = unit.State(ctx)
		if err != nil {
			return webStatusReport{}, err
		}
	}
	if unit.Declared {
		status.Service = "externally managed"
	}
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return webStatusReport{}, err
	}
	if err == nil && webui.ManifestAliveContext(ctx, manifest) {
		status.PID = manifest.PID
		status.URL = manifest.URL
	}
	return status, nil
}

func formatWebStatus(status webStatusReport) string {
	state := "not running"
	if status.PID > 0 {
		state = fmt.Sprintf("running, pid %d, %s", status.PID, status.URL)
	}
	service := status.Service
	if status.State != "" {
		service += "; " + status.State
	}
	return fmt.Sprintf("web: %s\nservice: %s (%s)\n", state, service, status.Unit)
}

func externalWebServiceError(unit loginservice.WebUnit) error {
	return fmt.Errorf("another tool manages %s. Change the service in that tool's configuration", unit.Name())
}

func managedWeb(cmd *cobra.Command, deps Dependencies, service loginservice.WebUnit, options webui.Options, save, stop, rotate, noOpen bool) error {
	installed := service.Registered()
	ctx, out := cmd.Context(), cmd.OutOrStdout()
	if stop {
		if err := service.Stop(ctx); err != nil {
			return err
		}
		_, _ = fmt.Fprintln(out, "Stopped Albedo web. Its login service can start it again. To remove the service and clear saved networks, run albedo web --save without --allow.")
		return nil
	}
	if err := prepareManagedWebOptions(cmd, service, &options, save, installed); err != nil {
		return err
	}
	restart, err := managedWebNeedsRestart(ctx, service, save, rotate)
	if err != nil {
		return err
	}
	upgrade := checkManagedWebUpgrade(cmd, service, installed, restart)
	if upgrade {
		restart = true
	}
	conn, err := deps.Application.Connect(ctx)
	if err != nil {
		return err
	}
	if save {
		forgotten, err := saveManagedWebAllow(ctx, conn, service, options.Allow, installed)
		if err != nil {
			return err
		}
		if forgotten {
			_, _ = fmt.Fprintln(out, "Cleared the saved web networks.")
			return nil
		}
	}
	if err := applyManagedWebService(ctx, service, webGatewayArgs(options), save, installed, restart, rotate, upgrade); err != nil {
		return err
	}
	return waitWebLinks(cmd, deps, noOpen)
}

func prepareManagedWebOptions(cmd *cobra.Command, service loginservice.WebUnit, options *webui.Options, save, installed bool) error {
	if installed && !save && webListenerFlagsChanged(cmd) {
		return errors.New("albedo web has a login service; use albedo web install to change its listener, or albedo web uninstall to remove it")
	}
	if save && (options.Public != "" || options.TailnetHTTPS) {
		return errors.New("the web login service does not save --public-url or --tailnet-https")
	}
	if save && len(options.Allow) > 0 {
		var saved webui.Options
		if installed {
			var err error
			if saved, err = installedWebOptions(service); err != nil {
				return err
			}
			options.BindURL, options.NoAuthOverride = saved.BindURL, saved.NoAuthOverride
		}
		selection, err := webGatewaySelection(cmd, true)
		if err != nil {
			return err
		}
		selection.apply(options)
		limitInheritedNoAuth(saved, options, selection)
		if err := validateWebListener(*options); err != nil {
			return err
		}
	}
	for _, text := range options.Allow {
		if _, err := webui.ParseNetwork(text); err != nil {
			return err
		}
	}
	return nil
}

// managedWebNeedsRestart reports whether the managed service should restart.
// A keyless gateway does not hold the key, so a new link alone needs no
// restart. The stored key is revoked either way.
func managedWebNeedsRestart(ctx context.Context, service loginservice.WebUnit, save, rotate bool) (bool, error) {
	if !rotate || save {
		return save || rotate, nil
	}
	saved, err := installedWebOptions(service)
	if err != nil {
		return false, err
	}
	if manifest, err := webui.ReadManifest(webui.ManifestPath()); err == nil && webui.ManifestAliveContext(ctx, manifest) {
		if err := provenKeyless(manifest); err != nil {
			return false, err
		}
		return !manifest.NoAuth, nil
	}
	return !explicitlyKeyless(saved), nil
}

// checkManagedWebUpgrade reports whether a gateway from another build should be
// restarted because the service starts this installation.
// The restart is checked first and verified after (restartStaleService).
func checkManagedWebUpgrade(cmd *cobra.Command, service loginservice.WebUnit, installed, restart bool) bool {
	if !installed || restart || !service.StartsThisInstallation() {
		return false
	}
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err != nil || !webui.ManifestAliveContext(cmd.Context(), manifest) {
		return false
	}
	switch {
	case staleGateway(manifest, "") && manifest.Mode != webui.LaunchDetached && manifest.Mode != webui.LaunchForeground:
		if err = prepareServiceRestart(cmd.Context(), service, manifest); err != nil {
			_, _ = fmt.Fprintln(cmd.ErrOrStderr(), err)
			return false
		}
		return true
	case stuckGateway(manifest, ""):
		_, _ = fmt.Fprintf(cmd.ErrOrStderr(), "albedo web is running an older build; run %s\n", serviceByHand(service))
	}
	return false
}

func saveManagedWebAllow(ctx context.Context, conn *daemon.Connection, service loginservice.WebUnit, allow []string, installed bool) (bool, error) {
	settings, settingsErr := daemon.GetSettings(ctx, conn)
	if settingsErr != nil {
		return false, settingsErr
	}
	if _, err := daemon.PatchUI(ctx, conn, settings.UI.ETag, protocol.UISettingsPatch{WebAllow: protocol.SetPatch(slices.AppendSeq([]string{}, slices.Values(allow)))}); err != nil {
		return false, fmt.Errorf("cannot save the allowed networks: %w", err)
	}
	if installed && len(allow) == 0 {
		if err := service.Remove(ctx); err != nil {
			return false, err
		}
	} else if manifest, readErr := webui.ReadManifest(webui.ManifestPath()); !installed && readErr == nil && webui.ManifestAliveContext(ctx, manifest) {
		if exited, stopErr := stopGateway(ctx, manifest); !exited {
			return false, stopErr
		}
	}
	return len(allow) == 0, nil
}

func applyManagedWebService(ctx context.Context, service loginservice.WebUnit, args []string, save, installed, restart, rotate, upgrade bool) error {
	// Keep the registration present across reconfiguration. A failed restart
	// can be retried through the same native service.
	if save && installed {
		if err := service.Refresh(ctx, args...); err != nil {
			return err
		}
	}
	if installed && restart {
		if err := service.Stop(ctx); err != nil {
			return err
		}
	}
	if rotate {
		if err := removeStoredWebKey(); err != nil {
			return err
		}
	}
	if save && !installed {
		if err := service.Install(ctx, args...); err != nil {
			return err
		}
	} else if err := service.Start(ctx); err != nil {
		return err
	}
	if upgrade {
		replacement, err := waitWebManifest(ctx)
		if err != nil {
			return err
		}
		return checkUpgraded(replacement, "", serviceByHand(service))
	}
	return nil
}

// Declared registrations remain loaded. Stop the verified gateway cleanly so
// on-failure supervision leaves it stopped, including during key rotation.
func declaredWeb(cmd *cobra.Command, deps Dependencies, unit loginservice.WebUnit, stop, rotate, noOpen bool) error {
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	alive := err == nil && webui.ManifestAliveContext(cmd.Context(), manifest)
	if alive && !stop && (!rotate || manifest.NoAuth) {
		return reuseRunningDeclaredWeb(cmd, deps, manifest, rotate, noOpen)
	}
	pid, err := unit.DeclaredPID(cmd.Context())
	if err != nil {
		return err
	}
	if stop || rotate {
		if err = stopDeclaredWeb(cmd.Context(), unit, manifest, alive, pid); err != nil {
			return err
		}
		if stop {
			return nil
		}
		if err = removeStoredWebKey(); err != nil {
			return err
		}
	}
	if err = unit.StartDeclared(cmd.Context()); err != nil {
		return err
	}
	return waitWebLinks(cmd, deps, noOpen)
}

func reuseRunningDeclaredWeb(cmd *cobra.Command, deps Dependencies, manifest webui.Manifest, rotate, noOpen bool) error {
	// A keyless gateway does not hold the key; revoke it without a restart.
	if rotate {
		if err := provenKeyless(manifest); err != nil {
			return err
		}
		if err := removeStoredWebKey(); err != nil {
			return err
		}
	}
	return waitWebLinks(cmd, deps, noOpen)
}

func stopDeclaredWeb(ctx context.Context, unit loginservice.WebUnit, manifest webui.Manifest, alive bool, pid int) error {
	if pid == 0 && !alive {
		return nil
	}
	if !alive || pid != manifest.PID {
		return fmt.Errorf("%s has no matching ready gateway", unit.Name())
	}
	if exited, stopErr := stopGateway(ctx, manifest); !exited {
		return stopErr
	}
	return nil
}

func waitWebLinks(cmd *cobra.Command, deps Dependencies, noOpen bool) error {
	out := cmd.OutOrStdout()
	manifest, err := waitWebManifest(cmd.Context())
	if err != nil {
		return err
	}
	if urlOnly, _ := cmd.Flags().GetBool("print-url"); !urlOnly {
		_, _ = fmt.Fprintln(out, "Albedo web is running through its login service.")
		_, _ = fmt.Fprint(out, loginservice.LingerNote(cmd.Context()))
	}
	return printRunningWebLinks(cmd, deps, manifest, noOpen)
}

func waitWebManifest(parent context.Context) (webui.Manifest, error) {
	ctx, cancel := context.WithTimeout(parent, webGrace)
	defer cancel()
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	var err error
	var manifest webui.Manifest
	for {
		manifest, err = webui.ReadManifest(webui.ManifestPath())
		if err == nil && webui.ManifestAliveContext(ctx, manifest) {
			return manifest, nil
		}
		select {
		case <-ctx.Done():
			return manifest, fmt.Errorf("web login service did not start (check %s): %w", filepath.Join(config.HomeDir(), "web.log"), ctx.Err())
		case <-ticker.C:
		}
	}
}

type loginService = loginservice.Service

func userLoginService(role string) (loginService, error) {
	return loginservice.For(role, config.HomeDir())
}

// serverLock holds a per-home listener lock until the foreground server exits.
func serverLock(role string) (*os.File, error) {
	home := config.HomeDir()
	if err := os.MkdirAll(home, 0o700); err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(home)
	if err != nil {
		return nil, err
	}
	lock, err := config.OpenShared(root, role+".lock", os.O_RDWR)
	_ = root.Close()
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = lock.Close()
		return nil, fmt.Errorf("albedo %s is already running", role)
	}
	return lock, nil
}
