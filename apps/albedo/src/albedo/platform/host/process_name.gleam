//// Role aliases change the OS process name of a Python child without
//// changing Python's arguments. The alias lives in the virtual environment's
//// bin directory, or in `$ALBEDO_HOME/bin` for other interpreters.

import albedo_env
import albedo_file
import albedo_process
import albedo_sdk/settings
import gleam/int
import gleam/result

/// The interpreter of a macOS framework build, relative to its prefix.
const framework_app = "Resources/Python.app/Contents/MacOS/Python"

/// How many symbolic links `interpreter` follows to find a framework.
const link_hops = 40

/// A named executable for `python` in `role`, or the interpreter path when
/// naming is unavailable.
pub fn python(python: String, role: String) -> String {
  let venv = in_venv(python)
  let python = interpreter(python, venv)
  let name = case role, darwin() {
    "spare", True -> "albedo-kernel"
    _, _ -> "albedo-" <> role
  }
  // CPython looks for pyvenv.cfg beside the invoked executable or its
  // parent. An alias outside the venv would silently lose its dependencies.
  let bin = case venv {
    True -> albedo_file.dirname(python)
    False -> albedo_file.join(settings.home(), "bin")
  }
  let path = albedo_file.absolute(albedo_file.join(bin, name))
  case albedo_file.read_link(path) {
    Ok(link) if link == python -> path
    Ok(link) if venv ->
      case
        target(albedo_file.absolute_from(link, bin), link_hops)
        == target(python, link_hops)
      {
        True -> path
        False -> refresh(python, path)
      }
    _ -> refresh(python, path)
  }
}

/// A macOS framework's bin/python is a stub that re-execs Python.app's
/// executable, which then shows as "Python". The alias points at that one
/// instead. A venv keeps its stub, which tells the interpreter where it is.
fn interpreter(python: String, venv: Bool) -> String {
  let app =
    albedo_file.join(
      albedo_file.dirname(albedo_file.dirname(target(python, link_hops))),
      framework_app,
    )
  case darwin() && !venv && albedo_file.is_regular(app) {
    True -> app
    False -> python
  }
}

fn in_venv(python: String) -> Bool {
  let bin = albedo_file.dirname(python)
  albedo_file.is_regular(albedo_file.join(bin, "pyvenv.cfg"))
  || albedo_file.is_regular(albedo_file.join(
    albedo_file.dirname(bin),
    "pyvenv.cfg",
  ))
}

fn target(path: String, hops: Int) -> String {
  case hops, albedo_file.read_link(path) {
    0, _ -> path
    _, Ok(link) ->
      target(
        albedo_file.absolute_from(link, albedo_file.dirname(path)),
        hops - 1,
      )
    _, Error(_) -> path
  }
}

/// Replaces the alias through a temporary link renamed over it. Any failure
/// answers the interpreter itself.
fn refresh(python: String, path: String) -> String {
  let temporary =
    path
    <> "."
    <> albedo_env.os_pid()
    <> "."
    <> int.to_string(albedo_process.unique_positive_integer())
  let answer = case
    result.is_ok(albedo_file.make_parent(path))
    && result.is_ok(albedo_file.make_symlink(python, temporary))
    && result.is_ok(albedo_file.move(temporary, path))
  {
    True -> path
    False -> python
  }
  albedo_file.delete(temporary)
  answer
}

fn darwin() -> Bool {
  albedo_env.os_type() == albedo_env.Unix("darwin")
}
