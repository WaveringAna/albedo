package entrypoint

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
	"albedo/cli/internal/platform/loginservice"
)

func launchdStatus(view localdaemon.ServiceView) localdaemon.ServiceStatus {
	status := localdaemon.ServiceStatus{Unit: view.Unit.Name(), Class: view.Class, Problem: view.Problem, Manager: "launchd"}
	if view.Discovery.Kind == localdaemon.Running || view.Discovery.Kind == localdaemon.Stopping {
		status.Pid = view.Discovery.Snapshot.Pid
	}
	if job := view.Observation.Launchd; job != nil {
		status.MainPID, status.State = job.PID, job.State
		var notes []string
		if job.DomainAbsent {
			notes = append(notes, "GUI domain absent; service lifecycle unavailable")
		}
		if job.Disabled {
			notes = append(notes, "disabled override; to enable it, run launchctl enable "+view.Unit.Target())
		}
		if localdaemon.LaunchdDrift(view.Observation) {
			notes = append(notes, "loaded definition differs from file; reconcile with albedo daemon uninstall, then albedo daemon install")
		}
		if view.Class == localdaemon.ServiceRetrying {
			notes = append(notes, fmt.Sprintf("launchd may retry; runs=%d%s", job.Runs, launchdExit(job)))
		}
		if len(job.InheritedOverrides) > 0 {
			notes = append(notes, fmt.Sprintf("the login session sets %s, which can change how the daemon runs; to clear, run launchctl unsetenv %s", strings.Join(job.InheritedOverrides, ", "), strings.Join(job.InheritedOverrides, " ")))
		}
		status.Note = strings.Join(notes, "; ")
	}
	return status
}

func launchdExit(job *loginservice.LaunchdObservation) string {
	if job.ExitCode != nil {
		if reason := loginservice.ExitReason(*job.ExitCode); reason != "" {
			return fmt.Sprintf("; exit %d: %s", *job.ExitCode, reason)
		}
		return fmt.Sprintf("; last exit=%d", *job.ExitCode)
	}
	if job.Signal != nil {
		return fmt.Sprintf("; last signal=%d", *job.Signal)
	}
	if job.OSReason != "" {
		return "; last exit reason=" + job.OSReason
	}
	return ""
}

func launchdPartial(ctx context.Context, unit loginservice.DaemonUnit, verb string, cause error) error {
	observeCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
	defer cancel()
	after, err := unit.Observe(observeCtx)
	state := "unknown"
	if err == nil && after.Launchd != nil {
		state = "unloaded"
		if after.Launchd.Loaded {
			state = after.Launchd.State
		}
	}
	return fmt.Errorf("%s may have taken effect: %w; configuration left in place; service currently %s; inspect with albedo daemon status", verb, cause, state)
}

func (connector *connector) startLaunchd(ctx context.Context) (*daemon.Connection, error) {
	lock, err := localdaemon.LockLauncher(ctx, connector.options.HomeDir)
	if err != nil {
		return nil, err
	}
	defer func() { _ = lock.Close() }()
	view, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return nil, err
	}
	if view.Class == localdaemon.ManagedService {
		return connector.attachManaged(ctx, view.Discovery.Snapshot)
	}
	if err = view.LaunchdStartError(); err != nil {
		return nil, err
	}
	mark := localdaemon.MarkLogStart(connector.options.HomeDir)
	switch view.Class {
	case localdaemon.UnloadedService, localdaemon.ServiceIdle:
		return connector.startInactiveLaunchd(ctx, view, mark)
	case localdaemon.ServiceRetrying, localdaemon.ServiceTransition:
		return connector.awaitLaunchd(ctx, view.Observation, false, mark)
	case localdaemon.NoService, localdaemon.StandaloneBeside:
		return nil, &localdaemon.ServicePolicyChangedError{}
	case localdaemon.ManagedService, localdaemon.UnsafeService, localdaemon.UnknownService:
		return nil, view.MutationError()
	}
	return nil, view.MutationError()
}

func (connector *connector) startInactiveLaunchd(ctx context.Context, view localdaemon.ServiceView, mark localdaemon.LogStart) (*daemon.Connection, error) {
	if localdaemon.HomeHeld(connector.options.HomeDir) {
		return nil, errors.New("home is held; service start refused")
	}
	if !unchangedLaunchdFile(view) {
		return nil, errors.New("service file changed before start; left in place")
	}
	current, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return nil, err
	}
	if !sameLaunchdContract(view.Observation, current.Observation) || !unchangedLaunchdFile(view) || !localdaemon.SameServiceDefinition(view.Observation.Definition, current.Observation.Definition) {
		return nil, errors.New("service changed before start; configuration left in place")
	}
	if err = current.LaunchdStartError(); err != nil {
		return nil, err
	}
	if current.Class == localdaemon.ManagedService {
		return connector.attachManaged(ctx, current.Discovery.Snapshot)
	}
	if current.Class != view.Class {
		return connector.awaitLaunchd(ctx, view.Observation, false, mark)
	}
	if localdaemon.HomeHeld(connector.options.HomeDir) {
		return nil, errors.New("home is held; service start refused")
	}
	if err = submitLaunchdStartUnit(ctx, view); err != nil {
		return nil, err
	}
	connection, readyErr := connector.awaitLaunchd(ctx, view.Observation, true, mark)
	if readyErr != nil {
		return nil, launchdPartial(ctx, view.Unit, "service start", readyErr)
	}
	return connection, nil
}

func submitLaunchdStartUnit(ctx context.Context, view localdaemon.ServiceView) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	verb := "kickstart"
	var err error
	if view.Class == localdaemon.UnloadedService {
		verb = "bootstrap"
		err = view.Unit.Bootstrap(ctx)
	} else {
		err = view.Unit.Kickstart(ctx)
	}
	if err != nil {
		return launchdPartial(ctx, view.Unit, verb, err)
	}
	return nil
}

// awaitLaunchd waits as localdaemon.AwaitLaunchd does. If the job's spawn
// never reaches exec, it re-registers a CLI-owned agent once and waits again.
func (connector *connector) awaitLaunchd(ctx context.Context, initial loginservice.Observation, submitted bool, mark localdaemon.LogStart) (*daemon.Connection, error) {
	connection, err := localdaemon.AwaitLaunchd(ctx, connector.options.HomeDir, initial, submitted, mark)
	stuck, ok := errors.AsType[*localdaemon.LaunchdSpawnStuckError](err)
	if !ok {
		return connection, err
	}
	return connector.reregisterLaunchd(ctx, stuck)
}

// reregisterLaunchd boots out a CLI-owned agent whose spawn is stuck before
// exec and bootstraps it again from its unchanged file. The caller holds the
// launcher lock. No daemon runs under a spawn that has not reached exec, so
// the bootout ends no work.
func (connector *connector) reregisterLaunchd(ctx context.Context, stuck *localdaemon.LaunchdSpawnStuckError) (*daemon.Connection, error) {
	home := connector.options.HomeDir
	view, err := localdaemon.ObserveService(ctx, home)
	if err != nil {
		return nil, err
	}
	if !canReregisterLaunchd(view, stuck, home) {
		return nil, stuck
	}
	_, _ = fmt.Fprintf(connector.term.Err, "daemon service %s: spawn stuck before exec (pid %d); registering it again\n", view.Unit.Name(), stuck.PID)
	if err = view.Unit.Bootout(ctx); err != nil {
		return nil, launchdPartial(ctx, view.Unit, "bootout", err)
	}
	unloaded, err := awaitLaunchdUnloaded(ctx, view)
	if err != nil {
		return nil, err
	}
	if localdaemon.HomeHeld(home) {
		return nil, errors.New("home holder appeared after bootout; service left unloaded, file retained")
	}
	mark := localdaemon.MarkLogStart(home)
	if err = view.Unit.Bootstrap(ctx); err != nil {
		return nil, launchdPartial(ctx, view.Unit, "bootstrap", err)
	}
	connection, err := localdaemon.AwaitLaunchd(ctx, home, unloaded, true, mark)
	if err != nil {
		return nil, launchdPartial(ctx, view.Unit, "bootstrap", err)
	}
	return connection, nil
}

func canReregisterLaunchd(view localdaemon.ServiceView, stuck *localdaemon.LaunchdSpawnStuckError, home string) bool {
	job := view.Observation.Launchd
	return view.Observation.File == loginservice.OwnedFile &&
		view.Class == localdaemon.ServiceTransition &&
		job != nil &&
		job.State == "xpcproxy" &&
		job.PID == stuck.PID &&
		view.LaunchdStartError() == nil &&
		unchangedLaunchdFile(view) &&
		!localdaemon.HomeHeld(home)
}

func awaitLaunchdUnloaded(ctx context.Context, view localdaemon.ServiceView) (loginservice.Observation, error) {
	wait, stop := context.WithTimeout(ctx, 50*time.Second)
	defer stop()
	for {
		unloaded, err := view.Unit.Observe(wait)
		if err != nil {
			return loginservice.Observation{}, launchdPartial(ctx, view.Unit, "bootout", err)
		}
		if unloaded.Problem != "" || unloaded.File != loginservice.OwnedFile || unloaded.Launchd == nil || !unchangedLaunchdFile(view) {
			return loginservice.Observation{}, errors.New("service or file changed after bootout; file retained")
		}
		if !unloaded.Launchd.Loaded {
			return unloaded, nil
		}
		if err = launchdPoll(wait); err != nil {
			return loginservice.Observation{}, launchdPartial(ctx, view.Unit, "bootout", err)
		}
	}
}

func sameLaunchdContract(before, after loginservice.Observation) bool {
	left, right := before.Launchd, after.Launchd
	return right != nil && left != nil && left.Loaded == right.Loaded && left.Path == right.Path && localdaemon.SameServiceDefinition(left.Definition, right.Definition)
}

func (connector *connector) stopLaunchd(ctx context.Context, view localdaemon.ServiceView, kernels bool) error {
	switch view.Class {
	case localdaemon.NoService, localdaemon.StandaloneBeside, localdaemon.ManagedService, localdaemon.ServiceIdle, localdaemon.UnloadedService:
	case localdaemon.ServiceRetrying:
		advice := localdaemon.ServiceAdvice(view.Observation)
		return fmt.Errorf("no ready daemon stopped; launchd may retry%s; %s", launchdExit(view.Observation.Launchd), advice)
	case localdaemon.ServiceTransition, localdaemon.UnsafeService, localdaemon.UnknownService:
		return view.MutationError()
	}
	if view.Discovery.Kind != localdaemon.Running && view.Discovery.Kind != localdaemon.Stopping {
		if kernels && view.Class != localdaemon.NoService {
			return errors.New("no authenticated daemon available to end detached kernels")
		}
		return nil
	}
	if err := stopLaunchdDaemonProcess(ctx, view.Discovery, kernels); err != nil {
		return err
	}
	if view.Class == localdaemon.StandaloneBeside {
		_, _ = fmt.Fprintln(connector.term.Err, "independent daemon stopped; the registration may now claim the home")
		return nil
	}
	if view.Class != localdaemon.ManagedService {
		return nil
	}
	return connector.awaitLaunchdIdle(ctx, view)
}

func stopLaunchdDaemonProcess(ctx context.Context, discovery localdaemon.Discovery, kernels bool) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if discovery.Kind == localdaemon.Running {
		connection, err := daemon.Attach(ctx, discovery.Snapshot, nil)
		if err != nil {
			return err
		}
		defer connection.HTTPClient().CloseIdleConnections()
		if err = ctx.Err(); err != nil {
			return err
		}
		if err = daemon.StopDaemon(ctx, connection, kernels); err != nil {
			return err
		}
	}
	return daemon.WaitForExit(ctx, discovery.Snapshot.Pid)
}

func (connector *connector) awaitLaunchdIdle(ctx context.Context, view localdaemon.ServiceView) error {
	wait, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	for {
		after, err := view.Unit.Observe(wait)
		if err != nil {
			return err
		}
		if launchdChangedDuringShutdown(view, after) {
			return errors.New("target stopped; service changed during shutdown; no further mutation performed")
		}
		if launchdObservedIdle(after.Launchd) {
			_, _ = fmt.Fprintln(connector.term.Err, "target stopped; service observed idle")
			return nil
		}
		if err = launchdPoll(wait); err != nil {
			return fmt.Errorf("target stopped; service not observed idle: %w", err)
		}
	}
}

func launchdChangedDuringShutdown(view localdaemon.ServiceView, after loginservice.Observation) bool {
	if after.Problem != "" || (after.File != loginservice.OwnedFile && after.File != loginservice.DeclaredFile) {
		return true
	}
	if !unchangedLaunchdFile(view) || !sameLaunchdContract(view.Observation, after) {
		return true
	}
	job, initial := after.Launchd, view.Observation.Launchd
	return job.Runs != initial.Runs || (job.PID != 0 && job.PID != initial.PID) || job.Signal != nil
}

func launchdObservedIdle(job *loginservice.LaunchdObservation) bool {
	return job.State == "not running" && job.PID == 0 && job.ExitCode != nil && *job.ExitCode == 0
}

func launchdPoll(ctx context.Context) error {
	timer := time.NewTimer(100 * time.Millisecond)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

// unchangedLaunchdFile guards the owned file; a declared file's content is its
// owner's concern and the loaded registration is what the CLI controls.
func unchangedLaunchdFile(view localdaemon.ServiceView) bool {
	if view.Observation.File == loginservice.DeclaredFile {
		return true
	}
	if view.Observation.Info != nil {
		return view.Unit.Unchanged(view.Observation.Info, view.Observation.Data)
	}
	_, err := os.Lstat(view.Unit.Path())
	return errors.Is(err, os.ErrNotExist)
}

func launchdInstallAllowed(view localdaemon.ServiceView) error {
	if view.Observation.File != loginservice.OwnedFile && view.Observation.File != loginservice.AbsentFile {
		return view.Observation.FileOwnershipError()
	}
	if view.Problem != "" || !view.Observation.Available || view.Observation.Launchd == nil {
		return view.MutationError()
	}
	if view.Observation.Launchd.Disabled {
		return fmt.Errorf("service is disabled; Albedo leaves the override unchanged; to enable it, run launchctl enable %s", view.Unit.Target())
	}
	switch view.Class {
	case localdaemon.NoService, localdaemon.UnloadedService, localdaemon.ManagedService, localdaemon.ServiceIdle, localdaemon.ServiceRetrying, localdaemon.StandaloneBeside:
	case localdaemon.ServiceTransition, localdaemon.UnsafeService, localdaemon.UnknownService:
		return view.MutationError()
	}
	if !view.Observation.Launchd.Loaded && (view.Discovery.Kind == localdaemon.Running || view.Discovery.Kind == localdaemon.Stopping) {
		return errors.New("stop the independent daemon before install")
	}
	return nil
}

func (connector *connector) installLaunchd(parent context.Context) (string, error) {
	if err := localdaemon.ValidateServiceLauncher(connector.options); err != nil {
		return "", err
	}
	if _, err := localdaemon.LocalCommand(parent, connector.options); err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(parent, 5*time.Minute)
	defer cancel()
	lock, err := localdaemon.LockLauncher(ctx, connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	defer func() { _ = lock.Close() }()
	view, err := connector.observeLaunchdForInstall(ctx)
	if err != nil {
		return "", err
	}
	after, err := connector.publishLaunchdInstall(ctx, view)
	if err != nil {
		return "", err
	}
	if view.Observation.Launchd.Loaded {
		if !sameLaunchdContract(view.Observation, after.Observation) {
			return "", errors.New("registration changed after publication; file retained")
		}
		return formatRefreshedLaunchd(view, after), nil
	}
	return connector.bootstrapLaunchdInstall(ctx, after)
}

func (connector *connector) observeLaunchdForInstall(ctx context.Context) (localdaemon.ServiceView, error) {
	view, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return localdaemon.ServiceView{}, err
	}
	for view.Class == localdaemon.ServiceTransition {
		if err = launchdPoll(ctx); err != nil {
			return localdaemon.ServiceView{}, err
		}
		view, err = localdaemon.ObserveService(ctx, connector.options.HomeDir)
		if err != nil {
			return localdaemon.ServiceView{}, err
		}
		if view.Observation.File != loginservice.OwnedFile && view.Observation.File != loginservice.AbsentFile {
			return localdaemon.ServiceView{}, view.Observation.FileOwnershipError()
		}
	}
	if err = launchdInstallAllowed(view); err != nil {
		return localdaemon.ServiceView{}, err
	}
	return view, nil
}

func (connector *connector) publishLaunchdInstall(ctx context.Context, view localdaemon.ServiceView) (localdaemon.ServiceView, error) {
	definition, err := view.Unit.Capture()
	if err != nil {
		return localdaemon.ServiceView{}, err
	}
	data, err := view.Unit.Render(definition)
	if err != nil {
		return localdaemon.ServiceView{}, err
	}
	current, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return localdaemon.ServiceView{}, err
	}
	if err = launchdInstallAllowed(current); err != nil {
		return localdaemon.ServiceView{}, err
	}
	if !sameLaunchdContract(view.Observation, current.Observation) || !unchangedLaunchdFile(view) {
		return localdaemon.ServiceView{}, errors.New("service changed before publication")
	}
	if !current.Observation.Launchd.Loaded && localdaemon.HomeHeld(connector.options.HomeDir) {
		return localdaemon.ServiceView{}, errors.New("home is held; nothing published")
	}
	if err = ctx.Err(); err != nil {
		return localdaemon.ServiceView{}, err
	}
	if !bytes.Equal(data, view.Observation.Data) {
		if _, err = view.Unit.Publish(data); err != nil {
			return localdaemon.ServiceView{}, launchdPartial(ctx, view.Unit, "publication", err)
		}
	}
	after, err := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err != nil {
		return localdaemon.ServiceView{}, launchdPartial(ctx, view.Unit, "publication", err)
	}
	if after.Observation.File != loginservice.OwnedFile || !bytes.Equal(after.Observation.Data, data) {
		return localdaemon.ServiceView{}, errors.New("file changed after publication; left in place")
	}
	return after, nil
}

func formatRefreshedLaunchd(view, after localdaemon.ServiceView) string {
	message := "service definition refreshed; registration state unchanged"
	if view.Class == localdaemon.ServiceRetrying {
		message += "; launchd retry remains active" + launchdExit(view.Observation.Launchd)
	}
	if localdaemon.LaunchdDrift(after.Observation) {
		message += "; loaded definition differs; use albedo daemon uninstall, then albedo daemon install"
	}
	return message
}

func (connector *connector) bootstrapLaunchdInstall(ctx context.Context, after localdaemon.ServiceView) (string, error) {
	if err := launchdInstallAllowed(after); err != nil {
		return "", fmt.Errorf("published file retained without bootstrap: %w", err)
	}
	if after.Observation.Launchd.Loaded || localdaemon.HomeHeld(connector.options.HomeDir) {
		return "", errors.New("registration or home holder appeared; published file retained")
	}
	if !after.Unit.Unchanged(after.Observation.Info, after.Observation.Data) {
		return "", errors.New("file changed before bootstrap; left in place")
	}
	if err := ctx.Err(); err != nil {
		return "", err
	}
	mark := localdaemon.MarkLogStart(connector.options.HomeDir)
	if err := after.Unit.Bootstrap(ctx); err != nil {
		return "", launchdPartial(ctx, after.Unit, "bootstrap", err)
	}
	connection, err := localdaemon.AwaitLaunchd(ctx, connector.options.HomeDir, after.Observation, true, mark)
	if err != nil {
		return "", launchdPartial(ctx, after.Unit, "bootstrap", err)
	}
	connection.HTTPClient().CloseIdleConnections()
	return "installed " + after.Unit.Name() + "; starts at login or through albedo", nil
}

func launchdOwnedSafe(observation loginservice.Observation) bool {
	return observation.Problem == "" && observation.File == loginservice.OwnedFile && observation.Available && observation.Launchd != nil
}

func (connector *connector) uninstallLaunchd(parent context.Context) (string, error) {
	ctx, cancel := context.WithTimeout(parent, 5*time.Minute)
	defer cancel()
	lock, err := localdaemon.LockLauncher(ctx, connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	defer func() { _ = lock.Close() }()
	// Removal authority comes from the file and manager contract, independently of discovery health.
	unit, err := loginservice.ForDaemon(connector.options.HomeDir)
	if err != nil {
		return "", err
	}
	original, err := unit.Observe(ctx)
	if err != nil {
		return "", err
	}
	if original.File == loginservice.AbsentFile && original.Problem == "" && original.Launchd != nil && !original.Launchd.Loaded {
		return "no daemon service is installed", nil
	}
	if original.Available && unit.RemovedButLoaded(original) {
		return connector.finishLaunchdRemoval(ctx, unit, original)
	}
	if !launchdOwnedSafe(original) {
		return "", errors.New("service contract unavailable or unsupported; registration and file retained")
	}
	if err = connector.stopManagedLaunchdForUninstall(ctx, original); err != nil {
		return "", err
	}
	if err = bootoutLaunchdOwned(ctx, unit, original); err != nil {
		return "", err
	}
	return removeLaunchdPlist(ctx, unit, original)
}

func (connector *connector) stopManagedLaunchdForUninstall(ctx context.Context, original loginservice.Observation) error {
	view, discoverErr := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	// Without a classification the CLI cannot tell whether launchd runs a
	// ready daemon, and a bootout would end it without its shutdown.
	if discoverErr == nil && view.Class == localdaemon.UnknownService {
		return fmt.Errorf("service state unavailable; registration and file retained: %s", view.Problem)
	}
	// A running agent whose daemon discovery cannot reach may still be a
	// ready daemon, which only an HTTP shutdown ends with its kernels kept.
	if discoverErr != nil && original.Launchd.PID != 0 {
		return fmt.Errorf("daemon service runs a daemon that could not be reached; registration and file retained: %w", discoverErr)
	}
	if discoverErr == nil && view.Class == localdaemon.ManagedService {
		return connector.stopLaunchd(ctx, view, false)
	}
	return nil
}

func bootoutLaunchdOwned(ctx context.Context, unit loginservice.DaemonUnit, original loginservice.Observation) error {
	before, err := unit.Observe(ctx)
	if err != nil {
		return err
	}
	if !launchdOwnedSafe(before) || !unit.Unchanged(original.Info, original.Data) || (before.Launchd.Loaded && !sameLaunchdContract(original, before)) {
		return errors.New("service changed before uninstall; file retained")
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	if !before.Launchd.Loaded {
		return nil
	}
	deadline := time.Now().Add(50 * time.Second)
	if err = unit.Bootout(ctx); err != nil {
		return launchdPartial(ctx, unit, "bootout", err)
	}
	wait, stop := context.WithDeadline(ctx, deadline)
	defer stop()
	for {
		after, observeErr := unit.Observe(wait)
		if observeErr != nil {
			return launchdPartial(ctx, unit, "bootout", observeErr)
		}
		if !launchdOwnedSafe(after) || !unit.Unchanged(original.Info, original.Data) {
			return errors.New("service or file changed after bootout; file retained")
		}
		if !after.Launchd.Loaded {
			return nil
		}
		if err = launchdPoll(wait); err != nil {
			return launchdPartial(ctx, unit, "bootout", err)
		}
	}
}

func removeLaunchdPlist(ctx context.Context, unit loginservice.DaemonUnit, original loginservice.Observation) (string, error) {
	final, err := unit.Observe(ctx)
	if err != nil {
		return "", err
	}
	if !launchdOwnedSafe(final) || final.Launchd.Loaded || !unit.Unchanged(original.Info, original.Data) {
		return "", errors.New("service reappeared or file changed; file retained")
	}
	if err = ctx.Err(); err != nil {
		return "", err
	}
	if err = os.Remove(unit.Path()); err != nil {
		return "", err
	}
	return describePostRemoval(ctx, unit), nil
}

func describePostRemoval(ctx context.Context, unit loginservice.DaemonUnit) string {
	after, err := unit.Observe(ctx)
	if err != nil {
		return "file removed; final registration state unknown"
	}
	if after.Launchd != nil && after.Launchd.Loaded {
		return "file removed; registration has reappeared; no further mutation performed"
	}
	return "removed daemon registration and unchanged service file; next albedo starts standalone"
}

// finishLaunchdRemoval boots out this CLI's agent that launchd still holds
// after its plist was removed. As for any uninstall, a ready daemon the agent
// runs is first asked to stop over HTTP, and a failed shutdown ends the
// uninstall with nothing forced down.
func (connector *connector) finishLaunchdRemoval(ctx context.Context, unit loginservice.DaemonUnit, original loginservice.Observation) (string, error) {
	if err := connector.stopRemovedLaunchdDaemon(ctx, original); err != nil {
		return "", err
	}
	before, err := unit.Observe(ctx)
	if err != nil {
		return "", err
	}
	if !before.Available || !unit.RemovedButLoaded(before) || !sameLaunchdContract(original, before) {
		return "", errors.New("service changed before uninstall; registration retained")
	}
	if err = ctx.Err(); err != nil {
		return "", err
	}
	return bootoutRemovedLaunchd(ctx, unit)
}

func (connector *connector) stopRemovedLaunchdDaemon(ctx context.Context, original loginservice.Observation) error {
	view, discoverErr := localdaemon.ObserveService(ctx, connector.options.HomeDir)
	if err := checkRemovedLaunchdDiscovery(view, original, discoverErr); err != nil {
		return err
	}
	if discoverErr == nil && removedLaunchdMatchesDiscovery(view) {
		return stopDiscoveredRemovedLaunchd(ctx, view)
	}
	return nil
}

func checkRemovedLaunchdDiscovery(view localdaemon.ServiceView, original loginservice.Observation, discoverErr error) error {
	if discoverErr == nil && view.Class == localdaemon.UnknownService {
		return fmt.Errorf("service state unavailable; registration retained: %s", view.Problem)
	}
	if discoverErr != nil && original.Launchd != nil && original.Launchd.PID != 0 {
		return fmt.Errorf("daemon service runs a daemon that could not be reached; registration retained: %w", discoverErr)
	}
	return nil
}

func removedLaunchdMatchesDiscovery(view localdaemon.ServiceView) bool {
	job := view.Observation.Launchd
	return job != nil && job.Loaded && job.PID != 0 && job.PID == view.Discovery.Snapshot.Pid
}

func stopDiscoveredRemovedLaunchd(ctx context.Context, view localdaemon.ServiceView) error {
	pid := view.Observation.Launchd.PID
	switch view.Discovery.Kind {
	case localdaemon.Running:
		if pid != view.Discovery.Server.Pid {
			return view.MutationError()
		}
		connection, err := daemon.Attach(ctx, view.Discovery.Snapshot, nil)
		if err != nil {
			return err
		}
		defer connection.HTTPClient().CloseIdleConnections()
		if err = daemon.StopDaemon(ctx, connection, false); err != nil {
			return err
		}
		return daemon.WaitForExit(ctx, pid)
	case localdaemon.Stopping:
		return daemon.WaitForExit(ctx, pid)
	case localdaemon.Absent, localdaemon.Stale:
		return nil
	}
	return nil
}

func bootoutRemovedLaunchd(ctx context.Context, unit loginservice.DaemonUnit) (string, error) {
	deadline := time.Now().Add(50 * time.Second)
	if err := unit.Bootout(ctx); err != nil {
		return "", launchdPartial(ctx, unit, "bootout", err)
	}
	wait, stop := context.WithDeadline(ctx, deadline)
	defer stop()
	for {
		after, observeErr := unit.Observe(wait)
		if observeErr != nil {
			return "", launchdPartial(ctx, unit, "bootout", observeErr)
		}
		if after.File != loginservice.AbsentFile {
			return "", errors.New("a service file appeared after bootout; left in place")
		}
		if !after.Launchd.Loaded && after.Problem == "" {
			return "removed daemon registration whose service file was already gone; next albedo starts standalone", nil
		}
		if !unit.RemovedButLoaded(after) {
			return "", errors.New("service changed after bootout; no further mutation performed")
		}
		if err := launchdPoll(wait); err != nil {
			return "", launchdPartial(ctx, unit, "bootout", err)
		}
	}
}
