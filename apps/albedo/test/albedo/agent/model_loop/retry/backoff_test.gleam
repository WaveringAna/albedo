//// A stopped run must not wait out its retry backoff. The waits double to
//// 16 s, and an interrupted turn stays `interrupting` until its worker ends,
//// so a worker that sleeps through the stop holds the session that long.

import albedo/agent/model_loop/loop/retry
import albedo/records/storage/requests
import albedo/records/turn
import albedo_model as types
import gleam/erlang/process

pub fn a_stop_ends_the_retry_backoff_at_once_test() -> Nil {
  let done = process.new_subject()
  let latch = turn.latch()
  let worker =
    process.spawn(fn() {
      retry.backoff(requests.Turn, types.UnexpectedEnd, 60_000)
      process.send(done, Nil)
    })
  turn.cancel_call(worker, latch)
  assert process.receive(done, 10_000) == Ok(Nil)
}
