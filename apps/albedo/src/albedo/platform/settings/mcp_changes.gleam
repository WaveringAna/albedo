//// MCP definitions published since the daemon started. A turn checks one
//// revision; only an edit makes it read the current server names. No history
//// of deleted servers or credential material survives a publication.

import albedo_process/atomic
import albedo_process/pinned
import albedo_sdk/capabilities
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/result

type Snapshot {
  Snapshot(revision: Int, enabled: Dict(String, Int))
}

fn snapshots() -> pinned.Pinned(Snapshot) {
  pinned.new("albedo/platform/settings/mcp_changes")
}

fn snapshot(home: String) -> Snapshot {
  pinned.get(snapshots(), home) |> result.unwrap(Snapshot(0, dict.new()))
}

pub fn revision(home: String) -> Int {
  snapshot(home).revision
}

/// Record each enabled server's last edit. The settings lock orders writers.
pub fn published(
  home: String,
  enabled: List(String),
  changed: fn(String) -> Bool,
) -> Nil {
  let previous = snapshot(home)
  let next = previous.revision + 1
  let updates =
    list.map(enabled, fn(name) {
      let edited = case changed(name) {
        True -> next
        False -> dict.get(previous.enabled, name) |> result.unwrap(0)
      }
      #(name, edited)
    })
  pinned.put(snapshots(), home, Snapshot(next, dict.from_list(updates)))
}

pub opaque type Watch {
  Watch(checked: atomic.Atomic, loaded: List(String))
}

/// The servers selected at preparation, including any that were offline.
pub fn watch(revision: Int, loaded: List(String)) -> Watch {
  let checked = atomic.new(1)
  atomic.put(checked, 1, revision)
  Watch(checked, loaded)
}

/// A removed or edited server already in the composition always counts.
/// For a new server, apply the session's capability preferences first.
pub fn pending(
  watch: Watch,
  home: String,
  preferences: fn() -> Result(capabilities.Preferences, String),
) -> Result(Bool, String) {
  let checked = atomic.get(watch.checked, 1)
  let Snapshot(current, enabled) = snapshot(home)
  use <- bool.guard(when: current == checked, return: Ok(False))
  let replaced =
    list.any(watch.loaded, fn(name) {
      case dict.get(enabled, name) {
        Error(_) -> True
        Ok(edited) -> edited > checked
      }
    })
  use <- bool.guard(when: replaced, return: Ok(True))
  let added = dict.filter(enabled, fn(_, edited) { edited > checked })
  use selected <- result.try(case dict.is_empty(added) {
    True -> Ok(False)
    False -> {
      use preferences <- result.try(preferences())
      dict.keys(added)
      |> list.try_map(capabilities.enabled(preferences, capabilities.Mcp, _))
      |> result.map(list.contains(_, True))
    }
  })
  case selected {
    True -> Ok(True)
    False -> {
      atomic.put(watch.checked, 1, current)
      Ok(False)
    }
  }
}
