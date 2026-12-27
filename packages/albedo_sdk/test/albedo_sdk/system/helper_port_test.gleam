//// Tests for `albedo_sdk/helper_port`: pre-handshake crash handling, bounded
//// incomplete line accumulation and recovery, synchronous `close`, and a
//// `kill` that ends a helper too stuck to exit on its own.

import albedo_clock
import albedo_ports/subprocess
import albedo_property
import albedo_property/poll
import albedo_sdk/helper_port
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
