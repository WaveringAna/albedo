//// A manual clock exposes missed final probes, excess waits and duplicate
//// attempts without depending on scheduler timing.

import albedo_property
import albedo_property/poll
import gleam/int
import qcheck

pub fn observations_stop_on_the_first_matching_tick_or_the_deadline_test() -> Nil {
  use #(budget, interval, ready) <- albedo_property.run(
    100,
    qcheck.tuple3(
      qcheck.bounded_int(0, 64),
      qcheck.bounded_int(1, 12),
      qcheck.bounded_int(0, 64),
    ),
  )
  let start = -50
  use clock <- poll.with_manual_clock(start)
  let at =
    poll.observe(
      clock,
      poll.Deadline(start + budget),
      interval,
      clock.now_ms,
      fn(now) { now >= start + ready },
    )
  let ticks = { ready + interval - 1 } / interval
  assert at == start + int.min(budget, ticks * interval)
  assert clock.now_ms() == at
}

pub fn an_attempt_limit_counts_probes_instead_of_elapsed_time_test() -> Nil {
  use #(attempts, interval, cost) <- albedo_property.run(
    50,
    qcheck.tuple3(
      qcheck.bounded_int(1, 20),
      qcheck.bounded_int(1, 10),
      qcheck.bounded_int(1, 50),
    ),
  )
  use clock <- poll.with_manual_clock(0)
  let probe = fn() {
    clock.advance_ms(cost)
    clock.now_ms()
  }
  let last =
    poll.observe(clock, poll.Attempts(attempts), interval, probe, fn(_) {
      False
    })
  assert last == attempts * cost + { attempts - 1 } * interval
  assert clock.now_ms() == last
  let overdue =
    poll.observe(clock, poll.Deadline(last + 1), interval, probe, fn(_) {
      False
    })
  assert overdue == last + cost
  assert clock.now_ms() == overdue
}
