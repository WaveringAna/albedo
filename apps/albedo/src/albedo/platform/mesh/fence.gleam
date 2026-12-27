//// A missing marker means local operation. A damaged marker or an absent
//// controller must never turn an enrolled session back into a local one.

import albedo/platform/mesh/control
import albedo/platform/refusal.{type Refusal}
import albedo_file
import albedo_file/info
import albedo_json
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/result
import gleam/string

pub const restricted =
  "automatic failover is enabled; this session accepts only messages on its current owner"

const unavailable =
  "automatic failover could not confirm this computer owns the session"

type Marker {
  Local
  Protected
  Damaged
}

fn marker(home: String, id: String) -> Marker {
  use <- bool.guard(string.contains(id, "/"), Damaged)
  use <- bool.guard(string.contains(id, "\u{0}"), Damaged)
  let mesh = albedo_file.join(home, "mesh")
  let directory = albedo_file.join(mesh, "protected")
  case info.read_link(mesh) {
    Error(info.Missing) -> Local
    Ok(info.Info(kind: info.Directory, ..)) -> read_marker(directory, id)
    _ -> Damaged
  }
}

fn read_marker(directory: String, id: String) -> Marker {
  case info.read_link(directory) {
    Error(info.Missing) -> Local
    Ok(info.Info(kind: info.Directory, ..)) -> {
      let path = albedo_file.join(directory, id)
      case info.read_link(path) {
        Error(info.Missing) -> Local
        Ok(info.Info(kind: info.Regular, mode:, ..)) ->
          case int.bitwise_and(mode, 0o777) {
            0o600 -> Protected
            _ -> Damaged
          }
        _ -> Damaged
      }
    }
    _ -> Damaged
  }
}

/// Operations incompatible with failover also refuse an unreadable marker.
pub fn protected(home: String, id: String) -> Bool {
  marker(home, id) != Local
}

/// A native checkpoint requires positive evidence of enrollment.
pub fn enrolled(home: String, id: String) -> Bool {
  marker(home, id) == Protected
}

pub fn local(home: String, id: String) -> Result(Nil, Refusal) {
  use <- bool.guard(protected(home, id), Error(refusal.Unavailable(restricted)))
  Ok(Nil)
}

/// Only an explicit grant in one complete, unambiguous reply permits work.
fn granted(reply: BitArray) -> Bool {
  let decoder = {
    use ok <- decode.field("ok", decode.bool)
    decode.success(ok)
  }
  case albedo_json.decode(reply) {
    Ok(value) -> decode.run(value, decoder) == Ok(True)
    Error(_) -> False
  }
}

/// The actor orders this call against the checkpoint barrier. No store lock
/// is held while the controller contacts the quorum.
pub fn enter(
  home: String,
  id: String,
  generation: String,
  exchange: control.Exchange,
) -> Result(Bool, Refusal) {
  let denied = Error(refusal.Unavailable(unavailable))
  case marker(home, id) {
    Local -> Ok(False)
    Damaged -> denied
    Protected -> {
      let request = control.FailoverEnter(id, generation)
      case exchange(request) |> result.map(granted) {
        Ok(True) -> Ok(True)
        _ -> denied
      }
    }
  }
}
