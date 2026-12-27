//// A session's running mark on the bus, which the scheduler reads to skip a
//// busy session's heartbeat, is set while a turn runs and released however
//// the session stops: its turn completes, it is closed, or it is closed for
//// deletion. A leaked mark makes the session look busy forever. The mark
//// lives in the assembled actor and bus, so this runs a real session with a
//// scripted provider (`support/turn_harness`) instead of a probed daemon.

import albedo/platform/bus/bus
import albedo/session
import albedo/support/turn_harness as h
import albedo_property/poll
import gleam/erlang/process
import gleam/list

type Ending {
  Completed
  Closed
  Deleted
}

fn await_released(id: String, remaining: Int) -> Nil {
  case poll.eventually(remaining, 10, fn() { !bus.is_running(id) }) {
    True -> Nil
    False -> panic as "the stopped session kept its running mark"
  }
}

pub fn every_ending_releases_the_running_mark_test() -> Nil {
  list.each([Completed, Closed, Deleted], fn(ending) {
    let reached = process.new_subject()
    let harness =
      h.start([h.Reply([], h.Waits(reached, h.text_turn("done")))], [])
    assert !bus.is_running(harness.id)
    let _ = h.say(harness, "run")
    let assert Ok(release) = process.receive(reached, 20_000)
    assert bus.is_running(harness.id)
    case ending {
      Completed -> {
        process.send(release, Nil)
        h.idle(harness, 20_000)
      }
      Closed -> session.close(harness.session)
      Deleted -> {
        let assert Ok(Nil) = session.close_for_deletion(harness.session, 10_000)
        Nil
      }
    }
    await_released(harness.id, 10_000)
    process.send(release, Nil)
    h.stop(harness)
  })
}
