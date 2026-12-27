//// A session decides an admission at once and leaves its receipt's commit
//// to the store's writer. A session that waited for that commit itself
//// refused every read for as long as a slow disk held the writer. The
//// window opens only while the writer is busy, so `support/writer_step`
//// holds the writer of an in-process session (`support/turn_harness`) until
//// the admission's commit is queued behind it.

import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo/support/writer_step
import gleam/erlang/process
import gleam/list
import gleam/string

pub fn a_session_answers_while_its_admission_waits_for_the_writer_test() -> Nil {
  let harness = h.start([h.text("committed behind a slow commit")], [])
  let gate = writer_step.start(runtime.ledger(harness.host))
  let admitted = process.new_subject()
  process.spawn(fn() {
    process.send(admitted, h.say(harness, "admitted behind a slow commit"))
  })
  assert writer_step.queued(gate, "admit_pending") == "queued"
  // A slow commit delays the receipt, not the session.
  let assert Ok(_) = session.status_read(harness.session)
  assert process.receive(admitted, 0) == Error(Nil)
  assert writer_step.release(gate) == "released"
  let assert Ok(_) = process.receive(admitted, 20_000)
  h.idle(harness, 20_000)
  assert list.any(h.transcript(harness), fn(entry) {
    string.contains(h.describe(entry), "committed behind a slow commit")
  })
  h.stop(harness)
}
