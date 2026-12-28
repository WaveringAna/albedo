//// The host's services over workspace locations (`sdk/location`): whether
//// a workspace can be worked in, whether its folder exists, and how ssh
//// config labels a remote one's host. A remote workspace is asked on its
//// host through core's `ssh`. Extensions reach these through the `hosts`
//// capability `capability` builds.

import albedo/workspace/local_run
import albedo/workspace/ssh
import albedo_file
import albedo_process/pinned
import albedo_sdk/hosts
import albedo_sdk/local_command
import albedo_sdk/location.{
  type Failure, type Location, Invalid, Local, Remote, Unavailable,
}
import albedo_wire/sessions as wire
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// The `hosts` capability: probes, folder checks, and workspace resolution
/// on the hosts workspaces live on.
pub fn capability() -> hosts.Hosts {
  hosts.Hosts(observe: ssh.observe, exists:, workspace:)
}

/// A workspace a session can be created in or moved to: an existing absolute
/// local directory, or a remote location. A remote `~` is resolved against
/// that host's home, which connects to it (bounded); an absolute remote path
/// is taken as it is.
pub fn workspace(text: String) -> Result(Location, Failure) {
  use text <- result.try(remote_home(text))
  use at <- result.try(location.parse(text) |> result.map_error(Invalid))
  case at {
    Local(path) ->
      case is_directory(path) {
        True -> Ok(at)
        False ->
          Error(Invalid("workspace must be an existing absolute directory"))
      }
    Remote(..) -> Ok(at)
  }
}

/// `host:~/x` with the host's home in place of `~`; anything else as it is.
fn remote_home(text: String) -> Result(String, Failure) {
  case text, string.split_once(text, ":~") {
    "/" <> _, _ | "~" <> _, _ | _, Error(_) -> Ok(text)
    _, Ok(#(head, rest)) ->
      case string.contains(head, "/"), rest {
        True, _ -> Ok(text)
        False, "" | False, "/" <> _ -> {
          // Parse the head with a placeholder path, so a malformed host is
          // refused before anything connects to it.
          use at <- result.try(
            location.parse(head <> ":/") |> result.map_error(Invalid),
          )
          use target <- result.try(
            location.ssh_target(at)
            |> result.replace_error(Invalid("not a remote host")),
          )
          use home <- result.try(
            ssh.home(target) |> result.map_error(Unavailable),
          )
          Ok(head <> ":" <> home <> rest)
        }
        False, _ ->
          Error(Invalid("only ~ and ~/path can be resolved on a remote host"))
      }
  }
}

/// The session info wire, labelled with the user ssh config picks for it.
pub fn to_wire(at: Location) -> wire.SessionLocation {
  let #(user, host, path) = case at {
    Local(path) -> #(None, None, path)
    Remote(user, host, path) -> #(user, Some(host), path)
  }
  wire.SessionLocation(host:, user:, path:, label: location.label(at, ssh_user))
}

fn is_directory(path: String) -> Bool {
  albedo_file.is_absolute(path) && albedo_file.is_directory(path)
}

fn ssh_user_pin() -> pinned.Pinned(Result(String, Nil)) {
  pinned.new("albedo/workspace/locations/ssh_user")
}

/// The user `ssh -G` resolves for `host`, for host labels. It is kept in a
/// persistent term for the daemon's life, a miss included: there are a
/// handful of hosts, ssh config rarely changes, and a label is cosmetic, so
/// it never pays to ask again.
fn ssh_user(host: String) -> Result(String, Nil) {
  case pinned.get(ssh_user_pin(), host) {
    Ok(user) -> user
    Error(Nil) -> {
      let user = configured_user(host)
      pinned.put(ssh_user_pin(), host, user)
      user
    }
  }
}

fn configured_user(host: String) -> Result(String, Nil) {
  case
    local_run.run(local_command.Command(
      program: "ssh",
      args: ["-G", host],
      cwd: "/",
      timeout_ms: 2000,
      merge_stderr: False,
      cap: 8_388_608,
    ))
  {
    Ok(local_command.Exited(0, output)) ->
      output
      |> string.split("\n")
      |> list.find_map(fn(line) {
        case line {
          "user " <> user -> Ok(string.trim(user))
          _ -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
}

/// Whether a workspace's folder exists. A remote one is asked on its host
/// over the shared ControlMaster; a host not ready within `wait_ms` answers
/// why instead (0 takes only a recent probe, starting one in the background),
/// so an unreachable folder never reads as a missing one.
fn exists(workspace: Location, wait_ms: Int) -> Result(Bool, hosts.Failure) {
  case workspace, location.ssh_target(workspace) {
    Local(path), _ -> Ok(directory_exists(path))
    Remote(path:, ..), Ok(target) -> {
      use host <- result.try(case wait_ms {
        0 -> ssh.known(target)
        _ -> ssh.ready(target, wait_ms)
      })
      let request =
        json.object([
          #("route", json.string("exists")),
          #("dir", json.string(path)),
        ])
      ssh.gather(host, request, hosts.exists_ms)
      |> result.try(fn(answer) {
        json.parse(
          answer,
          decode.field("directory", decode.bool, decode.success),
        )
        |> result.replace_error("the gather on " <> target <> " answered badly")
      })
      |> result.map_error(hosts.Unreachable)
    }
    Remote(..), Error(Nil) -> Error(hosts.Unreachable("not a host"))
  }
}

// Observation accepts the Location value as supplied, including relative local
// paths. workspace() separately enforces the absolute-path creation contract.
fn directory_exists(path: String) -> Bool {
  albedo_file.is_directory(path)
}
