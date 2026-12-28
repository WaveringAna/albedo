//// Process-wide resources the host lends the SDK for work outside any
//// session: where albedo's shipped assets are, how to start its Python
//// scripts, and which CA roots its TLS clients trust. `sdk/priv`,
//// `sdk/helper`, the renderer, extension services and
//// workers such as Discord's bots, and every connection
//// `network_context.connection_options` opens use them, where no context
//// reaches.
////
//// The host builds the record and installs it once per VM before anything
//// reads it (`albedo/lifecycle/host_install`), and the record never changes
//// after that. It is pinned for the VM's life rather than captured, so the
//// declarations sealed in the extension cache never hold it. Every reader
//// asks for it when it runs. Before an install, `assets` answers `None` and
//// a launch answers `NotInstalled`, as a build without a priv directory
//// answers its own errors, and nothing crashes.
////
//// This is the one process-wide registration that carries host behavior
//// (robot-docs/extensions.md, "SDK imports and native bindings"). Pass
//// anything a session or a request scopes through a context instead.

import albedo_ports
import albedo_process/pinned
import gleam/dynamic.{type Dynamic}
import gleam/erlang/port.{type Port}
import gleam/option.{type Option, None}

/// A Python script to start, and how. The calling process owns the port it
/// opens.
pub type PythonScript {
  PythonScript(
    /// The script's file name, relative to the Python tree the launch
    /// reads it from.
    script: String,
    /// Names the OS process `albedo-<label>`.
    label: String,
    /// Variables added to the launch policy's environment, such as a bot's
    /// credentials, which never reach its arguments.
    environment: List(#(String, String)),
    /// Port settings added to the launch's own, such as line framing.
    settings: List(albedo_ports.Setting),
  )
}

/// What the host supplies.
pub type Resources {
  Resources(
    /// Albedo's shipped priv directory, with a link resolved to its target
    /// when the host installed it, or `None` for a build without one.
    assets: Option(String),
    /// Starts `assets/python/<script>` under the kernel interpreter, in the
    /// script's directory, with the daemon's trusted environment: a
    /// long-running helper an extension reads itself. The error says why it
    /// could not start, such as `python3 not found on PATH`.
    open_python: fn(PythonScript) -> Result(Port, String),
    /// Starts `<script>` from the kernel's own Python tree under the
    /// daemon's interpreter, with the cleaned environment a one-shot helper
    /// gets. The error says why it could not start.
    open_kernel_script: fn(PythonScript) -> Result(Port, String),
    /// The CA roots albedo's TLS clients verify servers against, as
    /// `public_key:cacerts_get/0` records or DER binaries, read each time a
    /// connection opens (`albedo_http/tls.Roots`). The host decides them:
    /// albedo's trust policy leaves out the roots an incident made unsafe.
    trusted_roots: fn() -> List(Dynamic),
  )
}

/// Why a launch did not start.
pub type LaunchError {
  /// Nothing installed host resources in this VM.
  NotInstalled
  /// The host's launch failed, with its reason.
  LaunchFailed(reason: String)
}

/// Installs `resources` for the rest of the VM's life. The host calls it
/// once at each entry point, before anything reads them; installing the
/// same record again changes nothing a reader sees.
pub fn install(resources: Resources) -> Nil {
  pinned.put(pins(), key, resources)
}

/// The installed resources, or `Error(Nil)` before an install.
fn installed() -> Result(Resources, Nil) {
  pinned.get(pins(), key)
}

/// The installed assets directory, or `None` before an install or for a
/// build without one.
pub fn assets() -> Option(String) {
  case installed() {
    Ok(resources) -> resources.assets
    Error(Nil) -> None
  }
}

/// The installed trusted CA roots. Before an install there are none, so
/// every certificate check fails rather than trusting roots albedo's policy
/// would leave out.
pub fn trusted_roots() -> List(Dynamic) {
  case installed() {
    Ok(resources) -> resources.trusted_roots()
    Error(Nil) -> []
  }
}

/// Starts a trusted Python helper through the installed `open_python`.
pub fn open_python(request: PythonScript) -> Result(Port, LaunchError) {
  launch(request, fn(resources) { resources.open_python })
}

/// Starts a script of the kernel's tree through the installed
/// `open_kernel_script`.
pub fn open_kernel_script(request: PythonScript) -> Result(Port, LaunchError) {
  launch(request, fn(resources) { resources.open_kernel_script })
}

fn launch(
  request: PythonScript,
  policy: fn(Resources) -> fn(PythonScript) -> Result(Port, String),
) -> Result(Port, LaunchError) {
  case installed() {
    Error(Nil) -> Error(NotInstalled)
    Ok(resources) ->
      case policy(resources)(request) {
        Ok(port) -> Ok(port)
        Error(reason) -> Error(LaunchFailed(reason))
      }
  }
}

/// The error's text, as a launch's caller reports it.
pub fn describe(error: LaunchError) -> String {
  case error {
    NotInstalled -> "albedo's host resources are not installed"
    LaunchFailed(reason) -> reason
  }
}

const key = "resources"

fn pins() -> pinned.Pinned(Resources) {
  pinned.new("albedo_sdk/host_resources")
}
