//// Tests for `albedo_sdk/helper_port`: pre-handshake crash handling, bounded
//// incomplete line accumulation and recovery, synchronous `close`, and a
//// `kill` that ends a helper too stuck to exit on its own. Only the live
//// reader can test timeout cancellation against duplicate and late replies.

import albedo_clock
import albedo_ports/subprocess
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/helper_port
import albedo_sdk/helper_trace
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

type Chunk {
  Chunk(size: Int, complete: Bool)
}

fn chunk_gen() -> qcheck.Generator(Chunk) {
  let size =
    qcheck.from_weighted_generators(#(5, qcheck.bounded_int(1, 4096)), [
      #(
        3,
        qcheck.bounded_int(
          helper_port.max_line_bytes / 2,
          helper_port.max_line_bytes + 4096,
        ),
      ),
    ])
  qcheck.map2(size, qcheck.bool(), Chunk)
}

type BufferModel {
  BufferModel(pending_bytes: List(Int), overflowed: Bool, lines: List(Int))
}

fn model_step(model: BufferModel, chunk: Chunk) -> BufferModel {
  let pending = list.fold(model.pending_bytes, 0, fn(acc, n) { acc + n })
  let next_total = pending + chunk.size
  let exceeded = model.overflowed || next_total > helper_port.max_line_bytes
  case chunk.complete, exceeded {
    False, True ->
      BufferModel(pending_bytes: [], overflowed: True, lines: model.lines)
    False, False ->
      BufferModel(
        pending_bytes: [chunk.size, ..model.pending_bytes],
        overflowed: False,
        lines: model.lines,
      )
    True, True ->
      BufferModel(pending_bytes: [], overflowed: False, lines: model.lines)
    True, False ->
      BufferModel(pending_bytes: [], overflowed: False, lines: [
        next_total,
        ..model.lines
      ])
  }
}

pub fn line_buffer_bounds_incomplete_lines_and_recovers_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use chunks <- albedo_property.run(
    60,
    qcheck.generic_list(chunk_gen(), qcheck.bounded_int(1, 30)),
  )
  let init = #(helper_port.empty_line_buffer(), BufferModel([], False, []), [])
  let #(final_buf, final_model, actual_sizes) =
    list.fold(chunks, init, fn(acc, chunk) {
      let #(buf, model, sizes) = acc
      let payload = bit_array.from_string(string.repeat("a", chunk.size))
      let #(next_buf, maybe_line) =
        helper_port.push_chunk(buf, payload, chunk.complete)
      let next_model = model_step(model, chunk)
      assert next_buf.partial_bytes <= helper_port.max_line_bytes
      let next_sizes = case maybe_line {
        None -> sizes
        Some(line) -> [bit_array.byte_size(line), ..sizes]
      }
      #(next_buf, next_model, next_sizes)
    })
  assert final_buf.overflowed == final_model.overflowed
  assert actual_sizes == final_model.lines
}

pub fn pre_handshake_crash_fails_promptly_test() -> Nil {
  let started = albedo_clock.monotonic_ms()
  let result =
    helper_port.open_with(
      fn() {
        process.kill(process.self())
        Error("unreachable")
      },
      fn(_) { Nil },
    )
  let elapsed = albedo_clock.monotonic_ms() - started
  assert result == Error("the helper process exited before opening")
  assert elapsed < 2000
}

pub fn oversized_pipe_line_and_sync_close_recover_cleanly_test() -> Nil {
  let assert Ok(python) = subprocess.on_path("python3")
  let lines = process.new_subject()
  let script =
    "import json, sys\nsys.stdout.write(json.dumps({'type': 'oversized', 'pad': 'x' * 17000000}) + '\\n')\nsys.stdout.write(json.dumps({'type': 'ready'}) + '\\n')\nsys.stdout.flush()\nfor raw in sys.stdin:\n    req = json.loads(raw)\n    sys.stdout.write(json.dumps({'type': 'reply', 'id': req['id'], 'ok': True, 'result': 'pong'}) + '\\n')\n    sys.stdout.flush()\n"
  let assert Ok(helper) =
    helper_port.open_command(python, ["-u", "-c", script], 65_536, fn(line) {
      process.send(lines, line)
    })
  // The oversized >16 MiB line is valid JSON that `on_line` would receive,
  // so only the line limit discards it. The ready event after it arrives.
  let assert Ok(ready) = process.receive(lines, 10_000)
  let assert Ok("ready") = json.parse(ready, decode.at(["type"], decode.string))
  // Subsequent RPC works after dropping the oversized line.
  let assert Ok(value) =
    helper_port.call(helper, [#("op", json.string("ping"))], 5000)
  let assert Ok("pong") = decode.run(value, decode.string)
  // `close` returns synchronously after the reader process has exited.
  let pid = helper_port.pid(helper)
  assert process.is_alive(pid)
  helper_port.close(helper)
  assert !process.is_alive(pid)
  // Repeated close is idempotent.
  helper_port.close(helper)
}

// The reader gets the delayed replies, including duplicates, before the next
// call's own answer. That answer is a barrier, not a race against a sleep.
fn with_reply_pipe(run: fn(helper_port.Helper) -> Nil) -> Nil {
  let assert Ok(python) = subprocess.on_path("python3")
  let script =
    "
import json, sys
held = []
for line in sys.stdin:
    req = json.loads(line)
    if req['op'] == 'plain':
        assert 'measure_v1' not in req
    else:
        assert req['measure_v1'] is True
    reply = dict(type='reply', id=req['id'], ok=req.get('ok', True),
                 result=req.get('index', -1), error='refused')
    if 'work' in req:
        reply['work_v1'] = req['work']
    if req['op'] == 'hold':
        held.append(reply)
        continue
    for old in reversed(held):
        print(json.dumps(old))
        print(json.dumps(old))
    held.clear()
    print(json.dumps(reply))
"
  let unsolicited = process.new_subject()
  let assert Ok(helper) =
    helper_port.open_command(python, ["-u", "-c", script], 65_536, fn(line) {
      process.send(unsolicited, line)
    })
  albedo_protect.finally(fn() { run(helper) }, fn() {
    helper_port.close(helper)
  })
  assert process.receive(unsolicited, 0) == Error(Nil)
}

fn work_fields(n: Int) -> List(#(String, json.Json)) {
  [
    #("elapsed_us", json.int(n)),
    #("requests", json.int(3)),
    #("rate_limits", json.int(1)),
    #("backoff_us", json.int(0)),
  ]
}

pub fn work_is_optional_and_never_changes_the_answer_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  use helper <- with_reply_pipe
  let late = process.new_subject()
  albedo_property.run(6, qcheck.bounded_int(0, 1000), fn(n) {
    use ok <- list.each([True, False])
    let valid = work_fields(n)
    let assert [_, ..rest] = valid
    let cases = [
      #([], None),
      #(valid, Some(helper_trace.Work(n, 3, 1, 0))),
      #(
        work_fields(9_007_199_254_740_991),
        Some(helper_trace.Work(9_007_199_254_740_991, 3, 1, 0)),
      ),
      #(work_fields(9_007_199_254_740_992 + n), None),
      #(work_fields(-1 - n), None),
      #(rest, None),
      #([#("elapsed_us", json.bool(True)), ..rest], None),
      #([#("extra", json.int(n)), ..valid], None),
    ]
    use #(fields, expected) <- list.each(cases)
    helper_trace.begin(fn(kind, _, _) { process.send(late, kind) })
    let work = case fields {
      [] -> []
      _ -> [#("work", json.object(fields))]
    }
    let reply =
      helper_port.call(
        helper,
        [#("op", json.string("call")), #("ok", json.bool(ok)), ..work],
        10_000,
      )
    let assert Some(span) = helper_trace.finish()
    assert span.before_us >= 0 && span.wait_us >= 0
    assert span.work == expected
    case ok {
      True -> {
        let assert Ok(value) = reply
        assert decode.run(value, decode.int) == Ok(-1)
        assert span.outcome == helper_trace.Answered
      }
      False -> {
        assert reply == Error("refused")
        assert span.outcome == helper_trace.Refused
      }
    }
  })
  let assert Ok(value) =
    helper_port.call(
      helper,
      [
        #("op", json.string("plain")),
        #("work", json.object(work_fields(1))),
      ],
      10_000,
    )
  assert decode.run(value, decode.int) == Ok(-1)
  assert helper_trace.finish() == None
  helper_port.close(helper)
  helper_trace.begin(fn(kind, _, _) { process.send(late, kind) })
  let assert Error(_) = helper_port.call(helper, [], 10_000)
  let assert Some(helper_trace.Span(
    outcome: helper_trace.Unavailable,
    work: None,
    ..,
  )) = helper_trace.finish()
  assert process.receive(late, 0) == Error(Nil)
}

pub fn timeouts_observe_only_their_own_first_late_reply_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  use helper <- with_reply_pipe
  let late = process.new_subject()
  // Fill the reader's budget plus one. The oldest must be evicted even
  // before the helper answers anything, and must not be reported again.
  let waits =
    list.repeat(Nil, helper_port.max_late + 1)
    |> list.index_map(fn(_, index) {
      helper_trace.begin(fn(kind, elapsed, work) {
        process.send(late, #(index, kind, elapsed, work))
        case index == helper_port.max_late {
          True -> panic as "failed observer"
          False -> Nil
        }
      })
      let ok = index % 2 == 0
      let fields = [
        #("op", json.string("hold")),
        #("index", json.int(index)),
        #("ok", json.bool(ok)),
        #("work", json.object(work_fields(index))),
      ]
      assert helper_port.call(helper, fields, 0)
        == Error("timed out waiting for the helper process")
      let assert Some(helper_trace.Span(
        wait_us: wait,
        outcome: helper_trace.TimedOut,
        work: None,
        ..,
      )) = helper_trace.finish()
      #(index, wait, ok)
    })
  let assert Ok(#(0, helper_trace.Evicted, _, None)) =
    process.receive(late, 10_000)
  let assert Ok(value) =
    helper_port.call(helper, [#("op", json.string("plain"))], 10_000)
  assert decode.run(value, decode.int) == Ok(-1)
  list.each(list.reverse(list.drop(waits, 1)), fn(expected) {
    let #(index, wait, ok) = expected
    let assert Ok(#(seen, kind, elapsed, work)) = process.receive(late, 0)
    assert seen == index
    assert elapsed >= wait
    assert work == Some(helper_trace.Work(index, 3, 1, 0))
    assert kind
      == case ok {
        True -> helper_trace.LateSuccess
        False -> helper_trace.LateError
      }
  })
  helper_port.close(helper)
  assert process.receive(late, 0) == Error(Nil)
}

// Force the interleaving a pipe cannot reliably schedule: the caller's
// receive expires, but before it can record the timeout the reader replies.
pub fn a_reply_racing_cancellation_still_counts_as_late_test() -> Nil {
  let late = process.new_subject()
  let frame = json.object([#("work_v1", json.object(work_fields(7)))])
  let assert Ok(reply) = json.parse(json.to_string(frame), decode.dynamic)
  helper_trace.begin(fn(kind, _, work) { process.send(late, #(kind, work)) })
  let assert Some(wait) = helper_trace.start()
  helper_trace.reply(wait, True, reply)
  assert process.receive(late, 0) == Error(Nil)
  helper_trace.timed_out(wait)
  let assert Some(helper_trace.Span(
    outcome: helper_trace.TimedOut,
    work: None,
    ..,
  )) = helper_trace.finish()
  assert process.receive(late, 0)
    == Ok(#(helper_trace.LateSuccess, Some(helper_trace.Work(7, 3, 1, 0))))
  assert process.receive(late, 0) == Error(Nil)
}

pub fn kill_ends_a_helper_that_ignores_stdin_test() -> Nil {
  let assert Ok(python) = subprocess.on_path("python3")
  let assert Ok(kill) = subprocess.on_path("kill")
  let lines = process.new_subject()
  // Never reads stdin, so closing the port alone would leave it running.
  let script =
    "import json, os, time\nprint(json.dumps({'type': 'pid', 'pid': os.getpid()}), flush=True)\nwhile True:\n    time.sleep(1)\n"
  let assert Ok(helper) =
    helper_port.open_command(python, ["-u", "-c", script], 65_536, fn(line) {
      process.send(lines, line)
    })
  let assert Ok(line) = process.receive(lines, 10_000)
  let assert Ok(pid) = json.parse(line, decode.at(["pid"], decode.int))
  let status = fn() {
    subprocess.execute(kill, ["-0", int.to_string(pid)], None, Some(2000)).0
  }
  assert status() == 0
  helper_port.kill(helper)
  assert !process.is_alive(helper_port.pid(helper))
  assert poll.settle_attempts(51, 100, status, fn(code) { code != 0 }) == 1
}
