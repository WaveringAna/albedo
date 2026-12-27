//// What a row costs comes from the reported usage of the calls around it,
//// and only while those calls carried the same prefix shape: a compaction
//// between two calls makes the growth of the second one's input mean
//// something else, so its rows go unpriced rather than wrongly priced. An
//// end-to-end run cannot read these per-row prices, so they are pinned here.

import albedo/agent/model_loop/loop
import albedo/records/storage/requests
import albedo/runtime
import albedo/session/session_fixture
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction/row
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sqlite
import gleam/dict
import gleam/dynamic/decode
import gleam/option.{None, Some}
import sqlight

fn call(
  db: sqlight.Connection,
  projection: String,
  input: Int,
  output: Int,
) -> Int {
  let assert Ok([id]) =
    albedo_sqlite.rows(
      "INSERT INTO provider_requests(session,kind,profile,provider,model,started_ms,finished_ms,outcome,head_hash,inputs,projection_hash,strategy,input_tokens,output_tokens) VALUES('costs','turn','p','responses:x','model',0,1,'ok','head',1,?,'rolling',?,?) RETURNING id",
      on: db,
      with: [sqlight.text(projection), sqlight.int(input), sqlight.int(output)],
      expecting: decode.field(0, decode.int, decode.success),
    )
  id
}

fn row(
  db: sqlight.Connection,
  produced: sqlight.Value,
  sent: sqlight.Value,
) -> Int {
  let assert Ok([seq]) =
    albedo_sqlite.rows(
      "INSERT INTO transcript(session,payload,produced_by,first_sent_by) VALUES('costs',X'00',?,?) RETURNING seq",
      on: db,
      with: [produced, sent],
      expecting: decode.field(0, decode.int, decode.success),
    )
  seq
}

pub fn rows_are_priced_only_across_calls_of_one_projection_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  session_fixture.create(host, "costs", "/tmp")
  let ledger = runtime.ledger(host)
  let assert Ok(seqs) =
    store.query(ledger, fn(db) {
      let first = call(db, "one", 100, 10)
      let second = call(db, "one", 150, 5)
      let third = call(db, "two", 400, 3)
      let none = sqlight.null()
      Ok([
        // The prompt only the first call sent: nothing came before it.
        row(db, none, sqlight.int(first)),
        // The first call's reply, then the tool result the second sent.
        row(db, sqlight.int(first), sqlight.int(second)),
        row(db, none, sqlight.int(second)),
        // The second call's reply, then a prompt a call after a compaction
        // sent: its projection differs, so the growth means nothing.
        row(db, sqlight.int(second), sqlight.int(third)),
        row(db, none, sqlight.int(third)),
      ])
    })
  let assert Ok(costs) = requests.row_costs(ledger, "costs", seqs)
  let assert [prompt, reply, result, second_reply, after] = seqs
  assert dict.get(costs, prompt) == Error(Nil)
  assert dict.get(costs, reply) == Ok(10)
  assert dict.get(costs, result) == Ok(150 - 100 - 10)
  assert dict.get(costs, second_reply) == Ok(5)
  assert dict.get(costs, after) == Error(Nil)
  let text = types.Assistant("the same message")
  let make = fn(source) {
    let entry =
      transcript.Entry(text, None, None, None, Some(source), None, True)
    let assert Ok([item]) = row.history([entry])
    item
  }
  let earlier = make(transcript.SourceRef("costs", reply))
  let later = make(transcript.SourceRef("costs", second_reply))
  let copy = row.wrote(text)
  let foreign = make(transcript.SourceRef("other", reply))
  let route = size.Route("", "model", size.by_bytes)
  let estimate = size.estimate(route, [text])
  assert loop.row_sizes(ledger, "costs", route, [earlier, later, copy, foreign])
    == [
      size.Measured(10, size.ReportedUsage),
      size.Measured(5, size.ReportedUsage),
      estimate,
      estimate,
    ]
  assert loop.row_sizes(ledger, "costs", route, [later])
    == [size.Measured(5, size.ReportedUsage)]
  // One stored row split into parts is not charged its whole cost per part.
  assert loop.row_sizes(ledger, "costs", route, [earlier, earlier])
    == [estimate, estimate]
  runtime.stop(host)
}
