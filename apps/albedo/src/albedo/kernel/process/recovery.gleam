//// Attachment and recovery policy only. The native driver owns connection
//// identities, timers, protocol state and all effects. Times here are
//// monotonic milliseconds.

import albedo/kernel/protocol/cell_status
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Place {
  Local
  Remote
}

pub type Reattach {
  AttachAgain
  Orphan
  Expire
}

pub type Reachability {
  Gone
  Stopped
  Busy
}

pub type Hello {
  ConfirmLoss
  RetryConnection
  AwaitHello
}

// A remote connection with a grace deadline is bounded by that deadline,
// not the local attempt limit. Losing SSH alone does not prove kernel death.
pub fn reattach(
  place: Place,
  attempts: Int,
  give_up: Option(Int),
  now: Int,
) -> Reattach {
  case place, give_up {
    Remote, Some(deadline) ->
      case now >= deadline {
        True -> Expire
        False -> AttachAgain
      }
    _, _ if attempts >= 40 -> Orphan
    _, _ -> AttachAgain
  }
}

pub fn lost_at(
  place: Place,
  give_up: Option(Int),
  grace_seconds: Int,
  now: Int,
) -> Option(Int) {
  case place, give_up {
    Remote, None -> Some(now + { grace_seconds + 60 } * 1000)
    _, _ -> give_up
  }
}

pub fn backoff(place: Place, attempts: Int) -> Int {
  let maximum = case place {
    Local -> 2000
    Remote -> 30_000
  }
  int.min(maximum, 50 * power_of_two(int.min(attempts, 10)))
}

fn power_of_two(exponent: Int) -> Int {
  use <- bool.guard(when: exponent <= 0, return: 1)
  2 * power_of_two(exponent - 1)
}

pub fn no_hello(reachability: Reachability) -> Hello {
  case reachability {
    Gone -> ConfirmLoss
    Stopped -> RetryConnection
    Busy -> AwaitHello
  }
}

// Only a local process inspection can contradict a bridge's "gone" result.
pub fn confirmed_gone(place: Place, local_process_exists: Bool) -> Bool {
  case place {
    Local -> !local_process_exists
    Remote -> True
  }
}

pub fn hello_deadline(
  place: Place,
  awaiting_attach_hello: Bool,
  hello_by: Int,
  startup_by: Int,
) -> Int {
  case place, awaiting_attach_hello {
    Local, True -> int.min(hello_by, startup_by)
    _, _ -> startup_by
  }
}

pub type ReattachTimer(identity) {
  ReattachTimer(armed: Option(identity), connection_open: Bool)
}

// Canceling a native timer cannot retract a message already in the mailbox.
pub fn accepts_timer(timer: ReattachTimer(identity), fired: identity) -> Bool {
  case timer {
    ReattachTimer(Some(armed), False) -> armed == fired
    _ -> False
  }
}

/// How long a cell claim asked at `now` may still wait: what is left before
/// `claims_by`, the deadline the last `open_claims` set. A turn's opening
/// waits on the claims for the calls a crash cut off, so they share it.
pub fn claim_wait(claims_by: Int, now: Int) -> Result(Int, Nil) {
  use <- bool.guard(when: claims_by <= now, return: Error(Nil))
  Ok(claims_by - now)
}

/// The cell id and done frame a cell claim's answer carries, when the cell
/// had ended. A backgrounded cell is journaled by the kernel's own
/// `cells.finish` later, so it carries nothing here.
pub fn late_claim(answer: Dynamic) -> Option(#(String, Dynamic)) {
  let claim = {
    use done <- decode.field("done", decode.dynamic)
    use id <- decode.subfield(["done", "id"], decode.string)
    use status <- decode.subfield(["done", "status"], decode.string)
    case cell_status.parse_wire(status) != Ok(cell_status.Backgrounded) {
      True -> decode.success(Some(#(id, done)))
      False -> decode.success(None)
    }
  }
  decode.run(answer, claim) |> result.unwrap(None)
}
