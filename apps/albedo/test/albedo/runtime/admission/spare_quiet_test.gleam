//// Spare kernels stay warm while released sessions wake, and only then.
////
//// A spare is a whole idle Python kernel: one kept after the wakes stop
//// holds its memory for good, and one retired while wakes still come
//// costs the next open a cold boot. The quiet timer can arrive after a
//// later wake has moved the demand on, so it must read the demand, not
//// trust itself. E2E checked this by scaling the daemon's clock and
//// waiting for real spares to exit; here the runtime reads a test clock
//// (`runtime.start_with_options`) and the test delivers each quiet timer.

import albedo/assembly/composition/extensions
import albedo/runtime
import albedo/runtime/state as runtime_state
import albedo_property
import albedo_property/poll
import gleam/erlang/process.{type Subject}

type Clock {
  Now(reply: Subject(Int))
  Set(Int)
}

fn clock() -> Subject(Clock) {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let subject = process.new_subject()
    process.send(ready, subject)
    tick(subject, 0)
  })
  let assert Ok(subject) = process.receive(ready, 10_000)
  subject
}

fn tick(subject: Subject(Clock), now: Int) -> Nil {
  case process.receive_forever(subject) {
    Now(reply) -> {
      process.send(reply, now)
      tick(subject, now)
    }
    Set(now) -> tick(subject, now)
  }
}

fn spare_ready(host: runtime.Runtime, tries: Int) -> Bool {
  poll.eventually(tries * 100, 100, fn() { runtime.spare_available(host) })
}

/// A real spare boots here, which can outlast eunit's default limit.
pub fn spares_stay_while_wakes_come_and_go_once_they_stop_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let time = clock()
  let assert Ok(host) =
    runtime.start_with_options(
      ":memory:",
      extensions.Config([], []),
      runtime.Options(..runtime.default_options(), spares: 1, now: fn() {
        process.call(time, 1000, Now)
      }),
    )
  // A released session woke: a spare warms.
  runtime.want_spares(host)
  assert spare_ready(host, 300)
  // A quiet timer before the minute is out, as one armed for an earlier
  // wake arrives, keeps it.
  process.send(time, Set(59_000))
  process.send(host.subject, runtime_state.SparesQuiet)
  assert runtime.spare_available(host)
  // Another wake at 1 s moves the demand to 61 s. Sent straight to the
  // runtime, so it is handled before the timers sent after it, and read
  // back before the clock moves.
  process.send(time, Set(1000))
  process.send(host.subject, runtime_state.WantSpares)
  assert runtime.spare_available(host)
  // The first wake's timer, due at 60 s, finds spares still wanted.
  process.send(time, Set(60_500))
  process.send(host.subject, runtime_state.SparesQuiet)
  assert runtime.spare_available(host)
  // A minute after the last wake, spares go.
  process.send(time, Set(61_000))
  process.send(host.subject, runtime_state.SparesQuiet)
  assert !runtime.spare_available(host)
  runtime.stop(host)
}
