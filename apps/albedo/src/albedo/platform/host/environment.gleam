//// The environment of the programs the daemon starts for a kernel or a model
//// tool, and how long a kernel outlives its daemon.

import albedo/platform/network/trust
import albedo_bytes/term
import albedo_env
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Daemon variables a child keeps. Every other `ALBEDO_` variable is
/// removed.
const kept = [
  "ALBEDO_HOME",
  "ALBEDO_DAEMON_NICE",
  "ALBEDO_SSH",
  "ALBEDO_CELL_BACKGROUND_SECONDS",
  "ALBEDO_REMOTE_IDLE_SECONDS",
  "ALBEDO_KERNEL_MEMORY_BYTES",
]

/// Suffixes of the names that hold provider credentials or client tokens.
const secret_suffixes = ["_API_KEY", "_TOKEN"]

/// A kernel's grace without `ALBEDO_KERNEL_GRACE_SECONDS`: an hour.
const default_grace_seconds = 3600

/// What the daemon's launch sets for its VM alone: the bootstrap's VM flags
/// and the variables `erl` exports. The bootstrap saves each as the launcher
/// had it in `ALBEDO_CALLER_<name>`, and marks that with `ALBEDO_CALLER_ENV`.
pub const launch_variables = [
  "ERL_FLAGS", "BINDIR", "ROOTDIR", "EMU", "PROGNAME",
]

/// The `open_port` `env` setting for a child: the trusted CA bundle, an
/// unset (`false`) for every daemon token and provider key, and the
/// launcher's values of `launch_variables`, keeping the user's shell and tool
/// environment. A port's environment adds to the inherited one, so removals
/// are named. Model tools must not inherit provider credentials or the
/// daemon's client token, and their OpenSSL trusts the roots the daemon does.
pub fn clean() -> List(#(Charlist, Dynamic)) {
  let removed =
    albedo_env.all()
    |> list.filter_map(fn(entry) {
      case blocked(entry.0) {
        True -> Ok(#(charlist.from_string(entry.0), dynamic.bool(False)))
        False -> Error(Nil)
      }
    })
  let restored =
    list.map(launched(albedo_env.lookup), fn(entry) {
      let value = case entry.1 {
        Some(value) -> term.to_dynamic(charlist.from_string(value))
        None -> dynamic.bool(False)
      }
      #(charlist.from_string(entry.0), value)
    })
  trust_environment()
  |> list.map(fn(entry) { #(entry.0, term.to_dynamic(entry.1)) })
  |> list.append(removed)
  |> list.append(restored)
}

/// The whole environment a launched kernel gets, as `clean` leaves the
/// daemon's: what a spare adopts, since it was started before the session
/// it serves.
pub fn adopted() -> Dict(String, String) {
  let trusted =
    list.map(trust_environment(), fn(entry) {
      #(charlist.to_string(entry.0), charlist.to_string(entry.1))
    })
  let restored = launched(albedo_env.lookup)
  let overridden =
    list.append(
      list.map(trusted, fn(entry) { entry.0 }),
      list.map(restored, fn(entry) { entry.0 }),
    )
  albedo_env.all()
  |> list.filter(fn(entry) {
    !blocked(entry.0) && !list.contains(overridden, entry.0)
  })
  |> list.append(trusted)
  |> list.append(
    list.filter_map(restored, fn(entry) {
      option.to_result(entry.1, Nil)
      |> result.map(fn(value) { #(entry.0, value) })
    }),
  )
  |> dict.from_list
}

/// Each of `launch_variables` with the launcher's value, `None` where it had
/// none, read through `lookup`. Empty when the bootstrap did not start this
/// VM, which leaves the variables as they are.
pub fn launched(
  lookup: fn(String) -> Option(String),
) -> List(#(String, Option(String))) {
  case lookup("ALBEDO_CALLER_ENV") {
    None -> []
    Some(_) ->
      list.map(launch_variables, fn(name) {
        #(name, lookup("ALBEDO_CALLER_" <> name))
      })
  }
}

/// Whether a child must not inherit the variable `name`.
pub fn blocked(name: String) -> Bool {
  case string.starts_with(name, "ALBEDO_") {
    True -> !list.contains(kept, name)
    False ->
      name == "PHOTON_PROJECT_SECRET"
      || list.any(secret_suffixes, string.ends_with(name, _))
  }
}

/// Seconds a kernel outlives its last attach: `ALBEDO_KERNEL_GRACE_SECONDS`
/// when it is a whole number of seconds, else an hour.
pub fn grace() -> Int {
  case albedo_env.lookup("ALBEDO_KERNEL_GRACE_SECONDS") {
    Some(text) ->
      case int.parse(text) {
        Ok(seconds) if seconds >= 0 -> seconds
        _ -> default_grace_seconds
      }
    None -> default_grace_seconds
  }
}

/// `SSL_CERT_FILE` and `NIX_SSL_CERT_FILE` naming the filtered CA bundle.
fn trust_environment() -> List(#(Charlist, Charlist)) {
  trust.environment()
}
