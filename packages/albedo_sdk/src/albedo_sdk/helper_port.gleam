//// A trusted helper with line-delimited JSON events and numbered replies.

import albedo_clock
import albedo_env/log
import albedo_ports
import albedo_process
import albedo_process/actor_call
import albedo_sdk/helper_trace.{type Wait}
import albedo_sdk/host_resources
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A running helper.
pub opaque type Helper {
  Helper(pid: Pid, commands: Subject(Command))
}

type Outcome =
  Result(Dynamic, String)

type Pending {
  Pending(reply: Subject(Outcome), wait: Option(Wait))
}

type Command {
  Call(fields: List(#(String, json.Json)), pending: Pending)
  Cancel(reply: Subject(Outcome))
  Notify(List(#(String, json.Json)))
  Close
  Kill
}

type Event {
  Commanded(Command)
  Ported(albedo_ports.Event)
  OwnerDown
}

type Reader {
  Reader(
    port: Port,
    on_line: fn(String) -> Nil,
    next: Int,
    pending: Dict(Int, Pending),
    late: List(#(Int, Wait)),
    lines: LineBuffer,
  )
}

/// Maximum cancelled observations per reader, oldest evicted first.
@internal
pub const max_late = 64

/// How long `open` waits for the port to open.
const open_timeout = 10_000

/// How long `close` waits for a graceful shutdown before killing the reader.
const close_timeout = 5000

/// Maximum buffered bytes for a single stdout line from a helper port.
pub const max_line_bytes = 16_777_216

/// A megabyte of heap and referenced binaries, in words.
const idle_words = 131_072

/// Starts the requested helper under the daemon's trusted environment and
/// answers once the port is open, so a missing python or script is reported
/// instead of a silent exit.
pub fn open(
  request: host_resources.PythonScript,
  on_line: fn(String) -> Nil,
) -> Result(Helper, String) {
  open_with(
    fn() {
      host_resources.open_python(request)
      |> result.map_error(host_resources.describe)
    },
    on_line,
  )
}

/// Opens an arbitrary local command over line-framed stdio for SDK tests.
@internal
pub fn open_command(
  executable: String,
  args: List(String),
  line_bytes: Int,
  on_line: fn(String) -> Nil,
) -> Result(Helper, String) {
  open_with(
    fn() {
      albedo_ports.start(executable, [
        albedo_ports.Args(args),
        albedo_ports.ExitStatus,
        albedo_ports.Binary,
        albedo_ports.UseStdio,
        albedo_ports.Hide,
        albedo_ports.Line(line_bytes),
      ])
    },
    on_line,
  )
}

@internal
pub fn open_with(
  start_port: fn() -> Result(Port, String),
  on_line: fn(String) -> Nil,
) -> Result(Helper, String) {
  let owner = process.self()
  let opened = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() { start(owner, opened, start_port, on_line) })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select_map(opened, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(albedo_clock.delay_ms(open_timeout))
  case outcome {
    Ok(Ok(Ok(commands))) -> {
      process.demonitor_process(monitor)
      Ok(Helper(pid, commands))
    }
    Ok(Ok(Error(reason))) -> {
      await_monitor(monitor)
      Error(reason)
    }
    Ok(Error(Nil)) -> Error("the helper process exited before opening")
    Error(Nil) -> {
      albedo_process.unlink_and_kill(pid)
      await_monitor(monitor)
      let _drained = process.receive(opened, 0)
      Error("the helper process did not start")
    }
  }
}

fn await_monitor(monitor: Monitor) -> Nil {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}

/// The reader's process, for monitoring.
pub fn pid(helper: Helper) -> Pid {
  helper.pid
}

fn start(
  owner: Pid,
  opened: Subject(Result(Subject(Command), String)),
  start_port: fn() -> Result(Port, String),
  on_line: fn(String) -> Nil,
) -> Nil {
  let owner_monitor = process.monitor(owner)
  case process.is_alive(owner) {
    False -> process.send(opened, Error("the helper owner exited"))
    True ->
      case start_port() {
        Error(reason) -> process.send(opened, Error(reason))
        Ok(port) -> {
          let commands = process.new_subject()
          process.send(opened, Ok(commands))
          let selector =
            process.new_selector()
            |> process.select_map(commands, Commanded)
            |> albedo_ports.select(port, Ported)
            |> process.select_specific_monitor(owner_monitor, fn(_) {
              OwnerDown
            })
          read(
            selector,
            Reader(port, on_line, 1, dict.new(), [], empty_line_buffer()),
          )
        }
      }
  }
}

fn read(selector: process.Selector(Event), reader: Reader) -> Nil {
  albedo_process.collect_over(idle_words)
  case process.selector_receive_forever(selector) {
    OwnerDown | Commanded(Close) -> shut(reader)
    Commanded(Kill) -> {
      albedo_ports.kill(reader.port)
      fail_pending(reader)
    }
    Commanded(Notify(fields)) -> {
      case command(reader.port, json.to_string(json.object(fields)) <> "\n") {
        Ok(Nil) -> read(selector, reader)
        Error(Nil) -> shut(reader)
      }
    }
    Commanded(Call(fields, pending)) ->
      read(selector, request(reader, fields, pending))
    Commanded(Cancel(reply)) -> read(selector, cancel(reader, reply))
    Ported(message) ->
      case message {
        albedo_ports.LineData(chunk, False) ->
          read(selector, append_chunk(reader, chunk))
        albedo_ports.LineData(chunk, True) ->
          read(selector, finish_line(reader, chunk))
        albedo_ports.Exited(status) -> {
          albedo_ports.close(reader.port)
          fail_pending(reader)
          reader.on_line(
            json.to_string(
              json.object([
                #("type", json.string("exited")),
                #("status", json.int(status)),
              ]),
            ),
          )
        }
        _ -> read(selector, reader)
      }
  }
}

@internal
pub type LineBuffer {
  LineBuffer(partial: List(BitArray), partial_bytes: Int, overflowed: Bool)
}

@internal
pub fn empty_line_buffer() -> LineBuffer {
  LineBuffer(partial: [], partial_bytes: 0, overflowed: False)
}

@internal
pub fn push_chunk(
  buffer: LineBuffer,
  chunk: BitArray,
  complete: Bool,
) -> #(LineBuffer, Option(BitArray)) {
  let next = buffer.partial_bytes + bit_array.byte_size(chunk)
  let exceeded = buffer.overflowed || next > max_line_bytes
  case complete, exceeded {
    False, True -> #(
      LineBuffer(partial: [], partial_bytes: 0, overflowed: True),
      None,
    )
    False, False -> #(
      LineBuffer(
        partial: [chunk, ..buffer.partial],
        partial_bytes: next,
        overflowed: False,
      ),
      None,
    )
    True, True -> {
      log.warning("dropping helper output line exceeding max_line_bytes")
      #(empty_line_buffer(), None)
    }
    True, False -> #(
      empty_line_buffer(),
      Some(bit_array.concat(list.reverse([chunk, ..buffer.partial]))),
    )
  }
}

fn append_chunk(reader: Reader, chunk: BitArray) -> Reader {
  let #(next, _) = push_chunk(reader.lines, chunk, False)
  Reader(..reader, lines: next)
}

fn finish_line(reader: Reader, chunk: BitArray) -> Reader {
  let #(next, line) = push_chunk(reader.lines, chunk, True)
  let updated = Reader(..reader, lines: next)
  case line {
    Some(bytes) -> line_from(updated, bytes)
    None -> updated
  }
}

fn shut(reader: Reader) -> Nil {
  albedo_ports.close(reader.port)
  fail_pending(reader)
}

fn fail_pending(reader: Reader) -> Nil {
  dict.each(reader.pending, fn(_, waiting) { fail(waiting) })
  list.each(reader.late, fn(entry) { helper_trace.evict(entry.1) })
}

fn fail(waiting: Pending) -> Nil {
  case waiting.wait {
    Some(wait) -> helper_trace.evict(wait)
    None -> Nil
  }
  process.send(waiting.reply, Error("the helper process exited"))
}

// Cancel withdraws only the reply address, not the helper's work. Keep
// neither that address nor the request in the bounded late-reply list.
fn cancel(reader: Reader, reply: Subject(Outcome)) -> Reader {
  let found =
    dict.fold(reader.pending, Error(Nil), fn(found, id, waiting) {
      case waiting.reply == reply {
        True -> Ok(#(id, waiting.wait))
        False -> found
      }
    })
  use match <- result_or(found, reader)
  let #(id, wait) = match
  let pending = dict.delete(reader.pending, id)
  case wait {
    None -> Reader(..reader, pending:)
    Some(wait) -> {
      let keep = case reader.late, list.length(reader.late) >= max_late {
        [#(_, oldest), ..rest], True -> {
          helper_trace.evict(oldest)
          rest
        }
        late, _ -> late
      }
      Reader(..reader, pending:, late: list.append(keep, [#(id, wait)]))
    }
  }
}

type Reply {
  Reply(id: Option(Int), outcome: Outcome)
}

fn reply_decoder() -> decode.Decoder(Reply) {
  use id <- decode.optional_field("id", None, decode.optional(decode.int))
  use ok <- decode.optional_field("ok", False, decode.bool)
  case ok {
    True -> {
      use value <- decode.optional_field("result", null(), decode.dynamic)
      decode.success(Reply(id, Ok(value)))
    }
    False -> {
      use error <- decode.optional_field(
        "error",
        None,
        decode.one_of(decode.optional(decode.string), [decode.success(None)]),
      )
      decode.success(Reply(
        id,
        Error(option.unwrap(error, "the helper process refused the request")),
      ))
    }
  }
}

/// A reply answers its pending request; every other line goes to `on_line`.
fn line_from(reader: Reader, line: BitArray) -> Reader {
  use text <- result_or(bit_array.to_string(line), reader)
  let parsed =
    json.parse(text, {
      use kind <- decode.optional_field("type", "", decode.string)
      decode.map(decode.dynamic, fn(frame) { #(kind, frame) })
    })
  case parsed {
    Error(_) -> reader
    Ok(#("reply", frame)) -> {
      use reply <- result_or(decode.run(frame, reply_decoder()), reader)
      use id <- result_or(option.to_result(reply.id, Nil), reader)
      deliver(reader, id, reply.outcome, frame)
    }
    Ok(_) -> {
      reader.on_line(text)
      reader
    }
  }
}

fn deliver(
  reader: Reader,
  id: Int,
  outcome: Outcome,
  frame: Dynamic,
) -> Reader {
  case dict.get(reader.pending, id) {
    Ok(waiting) -> {
      case waiting.wait {
        Some(wait) -> helper_trace.reply(wait, result.is_ok(outcome), frame)
        None -> Nil
      }
      process.send(waiting.reply, outcome)
      Reader(..reader, pending: dict.delete(reader.pending, id))
    }
    Error(_) -> {
      use popped <- result_or(list.key_pop(reader.late, id), reader)
      let #(wait, late) = popped
      helper_trace.reply(wait, result.is_ok(outcome), frame)
      Reader(..reader, late:)
    }
  }
}

/// JSON null as the decoder reads it, for a reply without a result.
fn null() -> Dynamic {
  atom.to_dynamic(atom.create("null"))
}

fn result_or(value: Result(a, e), default: b, next: fn(a) -> b) -> b {
  case value {
    Ok(value) -> next(value)
    Error(_) -> default
  }
}

fn request(
  reader: Reader,
  fields: List(#(String, json.Json)),
  waiting: Pending,
) -> Reader {
  let id = reader.next
  let line = json.to_string(json.object([#("id", json.int(id)), ..fields]))
  case command(reader.port, line <> "\n") {
    Ok(Nil) ->
      Reader(
        ..reader,
        next: id + 1,
        pending: dict.insert(reader.pending, id, waiting),
      )
    Error(Nil) -> {
      fail(waiting)
      reader
    }
  }
}

/// A request of `fields` answered by the helper's reply, or why it was not.
/// The caller waits at most `timeout` ms; a dead reader fails at once.
pub fn call(
  helper: Helper,
  fields: List(#(String, json.Json)),
  timeout: Int,
) -> Result(Dynamic, String) {
  let wait = helper_trace.start()
  let fields = case wait {
    Some(_) -> [#("measure_v1", json.bool(True)), ..fields]
    None -> fields
  }
  // Retire the alias even if the reader sent a payload concurrently with
  // the timeout. No late reply can stay in the caller's mailbox.
  use reply, monitor <- actor_call.with_reply(helper.pid)
  process.send(helper.commands, Call(fields, Pending(reply, wait)))
  let selector =
    process.new_selector()
    |> process.select_map(reply, Some)
    |> process.select_specific_monitor(monitor, fn(_) { None })
  case process.selector_receive(selector, timeout) {
    Ok(answer) -> {
      case wait {
        Some(wait) -> helper_trace.received(wait, option.is_some(answer))
        None -> Nil
      }
      option.unwrap(answer, Error("the helper process is not running"))
    }
    Error(Nil) -> {
      case wait {
        Some(wait) -> helper_trace.timed_out(wait)
        None -> Nil
      }
      process.send(helper.commands, Cancel(reply))
      Error("timed out waiting for the helper process")
    }
  }
}

/// Asks the helper to close and waits until its reader process and port exit.
/// Idempotent when already closed.
pub fn close(helper: Helper) -> Nil {
  stop(helper, Close)
}

/// Like `close`, but sends the helper's program KILL first, for one too stuck
/// to exit when its stdin closes.
pub fn kill(helper: Helper) -> Nil {
  stop(helper, Kill)
}

fn stop(helper: Helper, command: Command) -> Nil {
  use <- bool.guard(when: !process.is_alive(helper.pid), return: Nil)
  let monitor = process.monitor(helper.pid)
  process.send(helper.commands, command)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
  case
    process.selector_receive(selector, albedo_clock.delay_ms(close_timeout))
  {
    Ok(Nil) -> Nil
    Error(Nil) -> {
      albedo_process.unlink_and_kill(helper.pid)
      process.selector_receive_forever(selector)
    }
  }
}

/// Writes `data` to the port; an error when the port has closed.
fn command(port: Port, data: String) -> Result(Nil, Nil) {
  albedo_ports.send(
    port,
    bytes_tree.from_bit_array(bit_array.from_string(data)),
  )
  |> result.replace_error(Nil)
}

pub fn notify(helper: Helper, fields: List(#(String, json.Json))) -> Nil {
  process.send(helper.commands, Notify(fields))
}
