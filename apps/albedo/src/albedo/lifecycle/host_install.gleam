//// Albedo's host resources (`sdk/host_resources`): its priv directory,
//// resolved once, the two policies it starts Python scripts under, and the
//// CA roots its trust policy keeps (`network/trust`). Each
//// entry point installs them before anything reads them (robot-docs/
//// runtime.md, "Host resources"):
////
//// - `albedo.main`, first, for the daemon and the storage commands. That is
////   before a standby reads its module manifests and before
////   `boot_code.prepare` points the code path at its snapshot, which would
////   move what the application's priv directory answers.
//// - The root test runner, `test/albedo_test.gleam`, before any test.
////
//// A sealing VM (`build_identity.seal_build`) installs nothing: building the
//// extension declarations reads no host resource.
////
//// The record captures only the resolved directory, and each launch reads
//// the environment when it runs, so a standby that installs before its
//// handover launches with the daemon's environment after it.

import albedo/platform/host/environment
import albedo/platform/host/process_name
import albedo/platform/host/python_tree
import albedo/platform/network/trust
import albedo_bytes/term
import albedo_bytes/text
import albedo_file
import albedo_ports
import albedo_sdk/host_resources.{type PythonScript, Resources}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/list
import gleam/option.{type Option, None, Some}

/// Installs albedo's host resources for the rest of the VM's life.
pub fn install() -> Nil {
  let assets = priv_directory()
  host_resources.install(Resources(
    assets:,
    open_python:,
    open_kernel_script:,
    trusted_roots: trust.cacerts,
  ))
}

/// Albedo's priv directory, with a link resolved to its target: a
/// checkout's build tree links it to the source priv, and a rebuild by
/// another toolchain deletes that link under a running daemon until it
/// relinks it.
fn priv_directory() -> Option(String) {
  case text.from_characters(code_priv_dir(Albedo)) {
    Ok(Some(priv)) ->
      case albedo_file.read_link(priv) {
        Ok(target) ->
          Some(albedo_file.absolute_from(target, albedo_file.dirname(priv)))
        Error(_) -> Some(priv)
      }
    _ -> None
  }
}

/// Starts `assets/python/<script>` under the kernel interpreter, in the
/// script's directory, with the request's variables added to the daemon's
/// trusted environment.
fn open_python(request: PythonScript) -> Result(Port, String) {
  case python_tree.local_paths() {
    Error(python_tree.Unavailable(reason)) -> Error(reason)
    Ok(#(python, kernel)) -> {
      let path = albedo_file.join(albedo_file.dirname(kernel), request.script)
      let environment =
        list.append(
          list.map(trust.environment(), fn(entry) {
            #(entry.0, term.to_dynamic(entry.1))
          }),
          additions(request),
        )
      albedo_ports.start(process_name.python(python, request.label), [
        albedo_ports.Binary,
        albedo_ports.ExitStatus,
        albedo_ports.UseStdio,
        albedo_ports.Hide,
        albedo_ports.Args(["-u", path]),
        albedo_ports.Cd(albedo_file.dirname(path)),
        albedo_ports.Env(environment),
        ..request.settings
      ])
    }
  }
}

/// Starts `<script>` beside the kernel's own script under the daemon's
/// interpreter, with the request's variables added to the cleaned
/// environment.
fn open_kernel_script(request: PythonScript) -> Result(Port, String) {
  open_kernel_program(request, [], [])
}

/// The kernel launch policy with additional interpreter flags and script
/// arguments for daemon-owned programs.
pub fn open_kernel_program(
  request: PythonScript,
  flags: List(String),
  arguments: List(String),
) -> Result(Port, String) {
  case python_tree.local_paths() {
    Error(python_tree.Unavailable(reason)) -> Error(reason)
    Ok(#(python, kernel)) ->
      albedo_ports.start(process_name.python(python, request.label), [
        albedo_ports.Binary,
        albedo_ports.ExitStatus,
        albedo_ports.UseStdio,
        albedo_ports.Hide,
        albedo_ports.Args(
          list.append(flags, [
            "-u",
            albedo_file.join(albedo_file.dirname(kernel), request.script),
            ..arguments
          ]),
        ),
        albedo_ports.Env(list.append(environment.clean(), additions(request))),
        ..request.settings
      ])
  }
}

fn additions(request: PythonScript) -> List(#(Charlist, Dynamic)) {
  list.map(request.environment, fn(entry) {
    #(charlist.from_string(entry.0), term.to_dynamic(binary_to_list(entry.1)))
  })
}

type Application {
  Albedo
}

@external(erlang, "code", "priv_dir")
fn code_priv_dir(application: Application) -> Dynamic

@external(erlang, "erlang", "binary_to_list")
fn binary_to_list(text: String) -> Charlist
