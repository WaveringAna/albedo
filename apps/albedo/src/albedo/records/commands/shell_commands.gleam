//// Human shell commands are durable resources, independent of model tools/kernels.
//// The session actor serializes admission and transcript commitment. This owner
//// persists bounded sanitized output on the core writer, never whole job results.

import albedo/generated/sql/records/commands/shell_commands_sql
import albedo/platform/host/environment
import albedo/platform/host/python_tree
import albedo/platform/refusal.{type Refusal}
import albedo/records/commands/shell_capture
import albedo/records/storage/operations
import albedo_bytes
import albedo_bytes/term
import albedo_clock
import albedo_file
import albedo_ports
import albedo_protect
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/store
import albedo_sqlite/schema
import albedo_wire/sessions as wire
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub const output_limit = 16_777_216

/// The stored head of a command's output: what its receipt tells the model.
const preview_limit = 16_384

/// The head of the stored preview that clients receive; they page the rest.
const wire_preview_limit = 4096

/// The most one read of the retained output answers.
pub const page_limit = 65_536

const chunk_limit = 65_536

/// Where a human shell command stands. Only `Running` can still change.
pub type Status {
  Running
  Completed
  Cancelled
  Failed
  /// Its session stopped while it ran.
  Interrupted
}

/// The spelling of `status` in storage, on the wire and in the helper's frames.
pub fn status_name(status: Status) -> String {
  wire.shell_command_status_to_string(wire_status(status))
}

fn wire_status(status: Status) -> wire.ShellCommandStatus {
  case status {
    Running -> wire.ShellCommandStatusRunning
    Completed -> wire.ShellCommandStatusCompleted
    Cancelled -> wire.ShellCommandStatusCancelled
    Failed -> wire.ShellCommandStatusFailed
    Interrupted -> wire.ShellCommandStatusInterrupted
  }
}

fn status_decoder() -> decode.Decoder(Status) {
  use name <- decode.then(decode.string)
  case name {
    "running" -> decode.success(Running)
    "completed" -> decode.success(Completed)
    "cancelled" -> decode.success(Cancelled)
    "interrupted" -> decode.success(Interrupted)
    "failed" -> decode.success(Failed)
    _ -> decode.failure(Failed, "shell command status")
  }
}

/// Whether the session's transcript or inbox has taken the command's result.
pub type Delivery {
  Pending
  Delivered
  /// A rewind cut the transcript row it was attached to.
  Detached
  Unknown
}

fn delivery_decoder() -> decode.Decoder(Delivery) {
  use name <- decode.then(decode.string)
  case name {
    "pending" -> decode.success(Pending)
    "delivered" -> decode.success(Delivered)
    "detached" -> decode.success(Detached)
    "unknown" -> decode.success(Unknown)
    _ -> decode.failure(Unknown, "shell command delivery")
  }
}

pub type Command {
  Command(
    id: String,
    command: String,
    status: Status,
    exit_code: Option(Int),
    output: String,
    output_bytes: Int,
    truncated: Bool,
    error: Option(String),
    history_seq: Option(Int),
    delivery: Delivery,
    model_text_bytes: Int,
  )
}

pub type Frame {
  Output(String, Bool)
  Ended(Status, Option(Int), Option(String))
}

pub fn initialise_in(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(shell_commands_sql.create_capture_tables(db: db))
  use _ <- result.try(shell_commands_sql.add_delivery_column(db: db))
  use _ <- result.try(shell_commands_sql.index_delivery(db: db))
  use _ <- result.try(case capture_root(db) {
    Some(root) -> {
      use _ <- result.try(recover_captures(db, root))
      sweep_captures(db, root)
    }
    None -> Ok(Nil)
  })
  shell_commands_sql.mark_interrupted(db:)
}

/// A capture cut short by a crash keeps the prefix both its row and its file
/// hold, ending on a whole UTF-8 sequence, so pages read to a clean end.
fn recover_captures(
  db: sqlight.Connection,
  root: String,
) -> Result(Nil, String) {
  use running <- result.try(shell_commands_sql.recover_captures(db:))
  list.try_each(running, fn(row) {
    let path = capture_path(root, row.session, row.id)
    case shell_capture.size(path) {
      Error("missing") -> Ok(Nil)
      Error(error) -> Error(error)
      Ok(size) -> {
        use kept <- result.try(shell_capture.complete(
          path,
          int.min(size, row.output_bytes),
        ))
        use _ <- result.try(case kept < size {
          True -> shell_capture.truncate(path, kept)
          False -> Ok(Nil)
        })
        shell_commands_sql.save_recovered_capture(
          db: db,
          output: prefix(row.output, kept),
          output_bytes: kept,
          session: row.session,
          id: row.id,
        )
      }
    }
  })
}

/// Removes capture files no row names: a crash between a session's deletion
/// and its files' removal, or a fork whose transaction did not commit.
fn sweep_captures(db: sqlight.Connection, root: String) -> Result(Nil, String) {
  use sessions <- result.try(shell_capture.entries(root))
  list.try_each(sessions, fn(session) {
    use names <- result.try(shell_capture.entries(root <> "/" <> session))
    use kept <- result.try(shell_commands_sql.sweep_captures(
      db: db,
      session: session,
    ))
    case kept {
      [] -> shell_capture.remove(root <> "/" <> session)
      _ ->
        list.try_each(names, fn(name) {
          case list.contains(kept, name) {
            True -> Ok(Nil)
            False -> shell_capture.remove(capture_path(root, session, name))
          }
        })
    }
  })
}

fn stored_command(
  session: String,
  row: shell_commands_sql.StoredCommandRow,
) -> Result(Command, String) {
  use status <- result.try(
    decode.run(dynamic.string(row.status), status_decoder())
    |> result.replace_error(
      "Decoder failed, expected shell command status, got String in 2",
    ),
  )
  use delivery <- result.try(
    decode.run(dynamic.string(row.delivery), delivery_decoder())
    |> result.replace_error(
      "Decoder failed, expected shell command delivery, got String in 9",
    ),
  )
  let command =
    Command(
      id: row.id,
      command: row.command,
      status:,
      exit_code: row.exit_code,
      output: row.output,
      output_bytes: row.output_bytes,
      truncated: row.truncated != 0,
      error: row.error,
      history_seq: row.history_seq,
      delivery:,
      model_text_bytes: 0,
    )
  Ok(
    Command(
      ..command,
      model_text_bytes: string.code_unit_size(model_text(session, command)),
    ),
  )
}

fn find_in(
  db: sqlight.Connection,
  session: String,
  id: String,
) -> Result(Option(Command), String) {
  use rows <- result.try(shell_commands_sql.find_command(db:, session:, id:))
  case rows {
    [] -> Ok(None)
    [row, ..] -> stored_command(session, row) |> result.map(Some)
  }
}

pub fn read_in(
  db: sqlight.Connection,
  session: String,
  id: String,
) -> Result(Command, String) {
  use found <- result.try(find_in(db, session, id))
  option.to_result(found, "shell command not found")
}

/// The command, or `ShellCommandNotFound` when the session has none by that id.
pub fn read(
  ledger: store.Store,
  session: String,
  id: String,
) -> Result(Command, Refusal) {
  use found <- result.try(
    store.snapshot(ledger, find_in(_, session, id))
    |> refusal.storage,
  )
  option.to_result(found, refusal.ShellCommandNotFound)
}

fn pending_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(Command), String) {
  shell_commands_sql.pending_commands(db:, session:)
  |> result.try(list.try_map(_, stored_command(session, _)))
}

pub fn pending(
  ledger: store.Store,
  session: String,
) -> Result(List(Command), String) {
  store.snapshot(ledger, pending_in(_, session))
}

/// Attach the finished result to the user row written by the steering transaction.
pub fn attach_in(
  db: sqlight.Connection,
  session: String,
  id: String,
  seq: Int,
) -> Result(Nil, String) {
  use current <- result.try(read_in(db, session, id))
  case current.status, current.history_seq {
    Running, _ -> Error("shell command is still running")
    _, Some(_) -> Error("shell command is already attached")
    _, None ->
      shell_commands_sql.attach_in(
        db: db,
        history_seq: Some(seq),
        session: session,
        id: id,
      )
  }
}

pub fn mark_delivered_in(
  db: sqlight.Connection,
  session: String,
  id: String,
) -> Result(Command, String) {
  use _ <- result.try(shell_commands_sql.mark_delivered_in(
    db: db,
    session: session,
    id: id,
  ))
  read_in(db, session, id)
}

pub fn history_in(
  db: sqlight.Connection,
  session: String,
  first: Int,
  last: Int,
) -> Result(List(Command), String) {
  shell_commands_sql.history_commands(db:, session:, first:, last:)
  |> result.try(list.try_map(_, stored_command(session, _)))
}

/// Duplicate lookup precedes every mutable admission check, including the UUID age.
pub fn admit(
  ledger: store.Store,
  session: String,
  id: String,
  command: String,
  available: fn(sqlight.Connection) -> Result(Nil, Refusal),
) -> Result(#(Command, Bool), Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      use prior <- result.try(find_in(db, session, id) |> refusal.storage)
      case prior {
        Some(prior) if prior.command == command -> Ok(#(prior, False))
        Some(_) -> Error(refusal.ShellCommandConflict)
        None -> admit_new_in(db, session, id, command, available)
      }
    })
  })
}

fn admit_new_in(
  db: sqlight.Connection,
  session: String,
  id: String,
  command: String,
  available: fn(sqlight.Connection) -> Result(Nil, Refusal),
) -> Result(#(Command, Bool), Refusal) {
  use _ <- result.try(operations.validate_id(id, albedo_clock.system_ms()))
  use <- bool.guard(
    when: command == ""
      || string.code_unit_size(command) > 16_384
      || string.contains(command, "\u{0000}"),
    return: Error(refusal.InvalidShellCommand),
  )
  use _ <- result.try(available(db))
  use pending <- result.try(refusal.storage(pending_in(db, session)))
  // Reserve JSON-escaped command bytes and worst-case 4 KiB preview
  // plus metadata for every future outcome, not only today's preview.
  let reserved =
    list.fold(
      pending,
      string.code_unit_size(json.to_string(json.string(command))) + 12_288,
      fn(total, item) {
        total
        + string.code_unit_size(json.to_string(json.string(item.command)))
        + 12_288
      },
    )
  use <- bool.guard(
    when: list.any(pending, fn(item) { item.status == Running })
      || list.length(pending) >= 32
      || reserved > 524_288,
    return: Error(refusal.ShellCommandBusy),
  )
  use _ <- result.try(
    shell_commands_sql.admit(db: db, session: session, id: id, command: command)
    |> refusal.storage,
  )
  read_in(db, session, id)
  |> result.map(fn(item) { #(item, True) })
  |> refusal.storage
}

/// Strings reaching storage have already passed the helper's incremental sanitizer.
pub fn append(
  ledger: store.Store,
  session: String,
  id: String,
  text: String,
  truncated: Bool,
) -> Result(Command, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use current <- result.try(read_in(db, session, id))
      case current.status {
        Running -> append_running_in(db, session, id, current, text, truncated)
        _ -> Ok(current)
      }
    })
  })
}

fn append_running_in(
  db: sqlight.Connection,
  session: String,
  id: String,
  current: Command,
  text: String,
  truncated: Bool,
) -> Result(Command, String) {
  let text = prefix(text, int.max(0, output_limit - current.output_bytes))
  let preview = case
    current.output_bytes == string.code_unit_size(current.output)
  {
    True ->
      current.output
      <> prefix(
        text,
        int.max(0, preview_limit - string.code_unit_size(current.output)),
      )
    False -> current.output
  }
  let bytes = <<text:utf8>>
  use _ <- result.try(case capture_root(db) {
    Some(root) ->
      shell_capture.write_at(
        capture_path(root, session, id),
        current.output_bytes,
        bytes,
      )
    None -> insert_chunks(db, session, id, current.output_bytes, bytes)
  })
  use _ <- result.try(shell_commands_sql.append(
    db: db,
    output: preview,
    output_bytes: current.output_bytes + string.code_unit_size(text),
    truncated: case truncated || current.truncated {
      True -> 1
      False -> 0
    },
    session: session,
    id: id,
  ))
  read_in(db, session, id)
}

/// Captures of a database without a file (tests' in-memory stores) stay in
/// rows of at most `chunk_limit` bytes, so a page read loads at most a page
/// plus its two edge rows. Captures written before files were used are rows
/// too, and stay readable.
fn insert_chunks(
  db: sqlight.Connection,
  session: String,
  id: String,
  offset: Int,
  bytes: BitArray,
) -> Result(Nil, String) {
  let size = bit_array.byte_size(bytes)
  let length = int.min(size, chunk_limit)
  use <- bool.guard(size == 0, Ok(Nil))
  case
    bit_array.slice(bytes, 0, length),
    bit_array.slice(bytes, length, size - length)
  {
    Ok(chunk), Ok(rest) -> {
      use _ <- result.try(shell_commands_sql.insert_chunks(
        db: db,
        session: session,
        id: id,
        offset: offset,
        content: chunk,
      ))
      insert_chunks(db, session, id, offset + length, rest)
    }
    _, _ -> Error("invalid shell output chunk")
  }
}

/// Where a database file keeps its captures: `shell-output/<session>/<id>`
/// beside it. None for a database without a file.
fn capture_root(db: sqlight.Connection) -> Option(String) {
  case schema.main_database_path(db) {
    Ok("") | Error(_) -> None
    Ok(file) -> Some(albedo_file.dirname(file) <> "/shell-output")
  }
}

fn capture_path(root: String, session: String, id: String) -> String {
  root <> "/" <> session <> "/" <> id
}

/// Flushes a capture file and its name to disk. A command's outcome is only
/// recorded after this returns, so a recorded outcome never outlives its
/// output in a power loss.
pub fn sync(
  ledger: store.Store,
  session: String,
  id: String,
) -> Result(Nil, String) {
  with_root(ledger, fn(root) {
    shell_capture.sync(capture_path(root, session, id))
  })
}

/// Removes a deleted session's capture files, after its rows are gone.
pub fn remove_session(
  ledger: store.Store,
  session: String,
) -> Result(Nil, String) {
  with_root(ledger, fn(root) { shell_capture.remove(root <> "/" <> session) })
}

fn with_root(
  ledger: store.Store,
  apply: fn(String) -> Result(Nil, String),
) -> Result(Nil, String) {
  case store.snapshot(ledger, fn(db) { Ok(capture_root(db)) }) {
    Ok(Some(root)) -> apply(root)
    Ok(None) -> Ok(Nil)
    Error(error) -> Error(error)
  }
}

pub fn finish(
  ledger: store.Store,
  session: String,
  id: String,
  status: Status,
  exit_code: Option(Int),
  error: Option(String),
) -> Result(Command, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(shell_commands_sql.finish(
      db: db,
      status: status_name(status),
      exit_code: exit_code,
      error: error,
      session: session,
      id: id,
    ))
    read_in(db, session, id)
  })
}

/// At most `bytes` bytes of `text`, cut back to a UTF-8 boundary and copied
/// so the prefix does not keep `text` alive. Binary slices preserve the
/// boundary without allocating codepoint lists.
pub fn prefix(text: String, bytes: Int) -> String {
  let size = string.code_unit_size(text)
  case size <= bytes, bytes <= 0 {
    True, _ -> text
    _, True -> ""
    False, False ->
      case bit_array.slice(<<text:utf8>>, 0, bytes) {
        Ok(cut) -> utf8_prefix(cut)
        Error(Nil) -> text
      }
  }
}

/// The longest prefix of `bytes` that is UTF-8, copied. A cut through a
/// sequence at the end is dropped.
fn utf8_prefix(bytes: BitArray) -> String {
  let total = bit_array.byte_size(bytes)
  let from = int.max(0, total - 3)
  case bit_array.slice(bytes, from, total - from) {
    Ok(tail) ->
      case
        bit_array.slice(bytes, 0, from + shell_capture.complete_length(tail))
      {
        Ok(kept) ->
          case bit_array.to_string(copy(kept)) {
            Ok(text) -> text
            Error(Nil) -> albedo_bytes.utf8_lossy(copy(kept))
          }
        Error(Nil) -> ""
      }
    Error(Nil) -> ""
  }
}

/// The output page from byte `offset`, at most `limit` bytes. An offset past
/// the end or inside a UTF-8 sequence is not a page boundary.
fn slice(text: BitArray, offset: Int, limit: Int) -> Result(String, Refusal) {
  let size = bit_array.byte_size(text)
  use <- bool.guard(
    offset < 0 || offset > size,
    Error(refusal.InvalidShellOutputRange),
  )
  use rest <- result.try(
    bit_array.slice(text, offset, size - offset)
    |> result.replace_error(refusal.InvalidShellOutputRange),
  )
  case rest {
    <<byte, _:bytes>> if byte >= 0x80 && byte < 0xC0 ->
      Error(refusal.InvalidShellOutputRange)
    _ ->
      case bit_array.byte_size(rest) <= limit, limit <= 0 {
        True, _ ->
          bit_array.to_string(rest)
          |> result.replace_error(refusal.InvalidShellOutputRange)
        _, True -> Ok("")
        False, False -> {
          use cut <- result.try(
            bit_array.slice(rest, 0, limit)
            |> result.replace_error(refusal.InvalidShellOutputRange),
          )
          Ok(utf8_prefix(cut))
        }
      }
  }
}

@external(erlang, "binary", "copy")
fn copy(bytes: BitArray) -> BitArray

pub fn output(
  ledger: store.Store,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
) -> Result(#(String, Option(Int)), Refusal) {
  store.snapshot(ledger, fn(db) {
    use found <- result.try(refusal.storage(find_in(db, session, id)))
    use c <- result.try(option.to_result(found, refusal.ShellCommandNotFound))
    use _ <- result.try(
      case
        offset >= 0
        && offset <= c.output_bytes
        && limit >= 4
        && limit <= page_limit
      {
        True -> Ok(Nil)
        False -> Error(refusal.InvalidShellOutputRange)
      },
    )
    use #(bytes, start) <- result.try(case capture_root(db) {
      Some(root) ->
        case
          shell_capture.read_at(
            capture_path(root, session, id),
            offset,
            int.min(limit + 4, c.output_bytes - offset),
          )
        {
          Ok(bytes) -> Ok(#(bytes, offset))
          Error("missing") ->
            stored_chunks(db, session, id, offset, limit)
            |> refusal.storage
          Error(error) ->
            Error(refusal.Unavailable("shell output unreadable: " <> error))
        }
      None -> stored_chunks(db, session, id, offset, limit) |> refusal.storage
    })
    use text <- result.try(slice(bytes, offset - start, limit))
    let next = offset + string.code_unit_size(text)
    use _ <- result.try(case next == offset && offset < c.output_bytes {
      True -> Error(refusal.Unavailable("shell_output_lost"))
      False -> Ok(Nil)
    })
    Ok(
      #(text, case next < c.output_bytes {
        True -> Some(next)
        False -> None
      }),
    )
  })
}

/// The rows covering one page, joined, and the offset the first starts at.
fn stored_chunks(
  db: sqlight.Connection,
  session: String,
  id: String,
  offset: Int,
  limit: Int,
) -> Result(#(BitArray, Int), String) {
  use chunks <- result.try(shell_commands_sql.stored_chunks(
    db:,
    session:,
    id:,
    offset:,
    end_offset: offset + limit + 4,
  ))
  // At most a page plus its two edge rows of `chunk_limit` bytes each.
  let bytes =
    list.fold(chunks, <<>>, fn(acc, item) { <<acc:bits, item.content:bits>> })
  let start =
    list.first(chunks)
    |> result.map(fn(chunk) { chunk.offset })
    |> result.unwrap(offset)
  Ok(#(bytes, start))
}

/// The bounded preview shared by responses, session events and history.
pub fn to_wire(c: Command) -> wire.ShellCommand {
  wire.ShellCommand(
    id: c.id,
    command: c.command,
    status: wire_status(c.status),
    exit_code: c.exit_code,
    output: prefix(c.output, wire_preview_limit),
    output_bytes: c.output_bytes,
    model_text_bytes: c.model_text_bytes,
    truncated: c.truncated,
    error: c.error,
    history_seq: case c.history_seq {
      Some(0) -> None
      other -> other
    },
    delivery: case c.delivery {
      Unknown -> wire.ShellCommandDeliveryUnknown
      Pending -> wire.ShellCommandDeliveryPending
      Delivered -> wire.ShellCommandDeliveryDelivered
      Detached -> wire.ShellCommandDeliveryDetached
    },
  )
}

/// A finished command's receipt as its session reads it: the person's own
/// input, posted once under the command's id. A running turn reads it at its
/// next step; a resting session writes it into its transcript at once.
pub fn receipt(session: String, c: Command) -> input.Input {
  input.Input(
    session,
    input.Person,
    letter.Input(letter.Shelled),
    model_text(session, c),
    c.command,
    letter.Attach,
    input.Once(c.id),
  )
}

pub fn model_text(session: String, c: Command) -> String {
  "[Human shell command; not a model tool call]\n$ "
  <> c.command
  <> "\nStatus: "
  <> status_name(c.status)
  <> case c.exit_code {
    Some(code) -> " (exit " <> int.to_string(code) <> ")"
    None -> ""
  }
  <> "\n"
  <> prefix(c.output, preview_limit)
  <> "\nRead full retained output with await output.read_shell(\""
  <> c.id
  <> "\", offset=0, limit=4000). Continue with next_offset (UTF-8 bytes). Resource: /sessions/"
  <> session
  <> "/shell-commands/"
  <> c.id
  <> "/output"
  <> case c.truncated {
    True -> "\n[Output truncated at the 16 MiB capture limit.]"
    False -> ""
  }
}

pub fn decode_frame(text: String) -> Result(Frame, String) {
  json.parse(text, {
    use kind <- decode.field("type", decode.string)
    case kind {
      "output" -> {
        use text <- decode.field("text", decode.string)
        use truncated <- decode.field("truncated", decode.bool)
        decode.success(Output(text, truncated))
      }
      "ended" -> {
        use status <- decode.field("status", status_decoder())
        use exit_code <- decode.field("exit_code", decode.optional(decode.int))
        use error <- decode.field("error", decode.optional(decode.string))
        decode.success(Ended(status, exit_code, error))
      }
      _ -> decode.failure(Output("", False), "shell frame")
    }
  })
  |> result.replace_error("invalid shell helper frame")
}

// The shell helper's port: its lifetime, its framed output and the owner's
// stop. Capture files and UTF-8 ranges live in shell_capture.

/// Starts the worker that runs `command` in `cwd` through
/// `priv/python/albedo_user_shell.py`. `receive` stores each frame; `failed`
/// hears why the command ended early. The worker stops the helper when the
/// calling process exits.
pub fn start(
  cwd: String,
  command: String,
  receive: fn(String) -> Result(Nil, String),
  failed: fn(String) -> Nil,
) -> process.Pid {
  let owner = process.self()
  process.spawn_unlinked(fn() {
    process.trap_exits(True)
    let monitor = process.monitor(owner)
    let ran =
      albedo_protect.rescue(fn() {
        run_shell_helper(cwd, command, monitor, receive, failed)
      })
    case ran {
      Ok(Nil) -> Nil
      Error(crash) ->
        failed(
          "shell helper "
          <> atom.to_string(crash.class)
          <> ": "
          <> albedo_protect.describe(crash.reason),
        )
    }
  })
}

fn run_shell_helper(
  cwd: String,
  command: String,
  monitor: process.Monitor,
  receive: fn(String) -> Result(Nil, String),
  failed: fn(String) -> Nil,
) -> Nil {
  case python_tree.local_paths() {
    Error(python_tree.Unavailable(why)) -> failed("shell helper error: " <> why)
    Ok(#(python, kernel)) -> {
      let script =
        filename_join(filename_dirname(kernel), "albedo_user_shell.py")
      let port =
        albedo_ports.open(python, [
          albedo_ports.Binary,
          albedo_ports.Packet(4),
          albedo_ports.UseStdio,
          albedo_ports.ExitStatus,
          albedo_ports.Hide,
          albedo_ports.Args(["-u", script]),
          albedo_ports.Env(environment.clean()),
        ])
      json.object([
        #("cwd", json.string(cwd)),
        #("command", json.string(command)),
      ])
      |> json.to_string
      |> bit_array.from_string
      |> albedo_ports.command(port, _)
      let worker = Worker(port:, monitor:, receive:, failed:)
      albedo_protect.finally(fn() { serve(worker, False) }, fn() {
        albedo_ports.close(port)
      })
    }
  }
}

/// Asks the worker to stop its command. The helper ends its process group
/// and the worker reports the end as usual.
pub fn stop(worker: process.Pid) -> Nil {
  process.send(stop_subject(worker), Nil)
}

fn stop_subject(worker: process.Pid) -> process.Subject(Nil) {
  process.unsafely_create_subject(
    worker,
    atom.to_dynamic(atom.create("albedo_shell_stop")),
  )
}

type Worker {
  Worker(
    port: Port,
    monitor: process.Monitor,
    receive: fn(String) -> Result(Nil, String),
    failed: fn(String) -> Nil,
  )
}

type WorkerEvent {
  Frame(BitArray)
  HelperExited(status: Int)
  PortExited(reason: Dynamic)
  OwnerDown
  StopAsked
  Ignored
}

fn worker_events(worker: Worker) -> process.Selector(WorkerEvent) {
  let port = worker.port
  let port_term = term.to_dynamic(port)
  process.new_selector()
  |> albedo_ports.select(port, fn(event) {
    case event {
      albedo_ports.Data(data) -> Frame(data)
      albedo_ports.Exited(status) -> HelperExited(status)
      _ -> Ignored
    }
  })
  |> process.select_record(atom.create("EXIT"), 2, fn(message) {
    let from = decode.run(message, decode.at([1], decode.dynamic))
    let reason = decode.run(message, decode.at([2], decode.dynamic))
    case from, reason {
      Ok(from), Ok(reason) if from == port_term -> PortExited(reason)
      _, _ -> Ignored
    }
  })
  |> process.select_specific_monitor(worker.monitor, fn(_) { OwnerDown })
  |> process.select_map(stop_subject(process.self()), fn(_) { StopAsked })
}

/// Stores each frame while `ended` is not yet seen. One bounded frame is
/// outstanding: acknowledging only after its storage callback applies
/// backpressure all the way to the child.
fn serve(worker: Worker, ended: Bool) -> Nil {
  case process.selector_receive_forever(worker_events(worker)) {
    Frame(data) -> handle_frame(worker, data, ended)
    StopAsked -> {
      albedo_ports.command(worker.port, <<"stop">>)
      serve(worker, ended)
    }
    OwnerDown -> {
      // Closing stdin makes the helper terminate its owned group. It is
      // intentionally not killed: its checked TERM/KILL ladder must finish.
      albedo_ports.close(worker.port)
      worker.failed("session owner stopped")
    }
    HelperExited(_) if ended -> Nil
    HelperExited(code) ->
      worker.failed("shell helper exited: " <> int.to_string(code))
    PortExited(_) if ended -> Nil
    PortExited(reason) ->
      worker.failed("shell helper port: " <> albedo_protect.describe(reason))
    Ignored -> serve(worker, ended)
  }
}

fn handle_frame(worker: Worker, data: BitArray, ended: Bool) -> Nil {
  let #(text, stored) = decode_and_store_frame(worker, data)
  case stored {
    Ok(Nil) -> {
      let ended = case decode_frame(text) {
        Ok(Ended(..)) -> True
        _ -> ended
      }
      albedo_ports.command(worker.port, <<"ack">>)
      serve(worker, ended)
    }
    Error(reason) -> {
      // Preserve the worker handle until group cleanup finishes. Do not
      // persist more frames after any capture failure.
      albedo_ports.command(worker.port, <<"stop">>)
      albedo_ports.command(worker.port, <<"ack">>)
      drain(worker, reason)
    }
  }
}

fn decode_and_store_frame(
  worker: Worker,
  data: BitArray,
) -> #(String, Result(Nil, String)) {
  case albedo_bytes.utf8(data) {
    Error(Nil) -> #("", Error("shell capture frame is not valid UTF-8"))
    Ok(text) -> {
      let stored = case albedo_protect.rescue(fn() { worker.receive(text) }) {
        Ok(stored) -> stored
        Error(crash) ->
          Error(
            "shell capture "
            <> atom.to_string(crash.class)
            <> ": "
            <> albedo_protect.describe(crash.reason),
          )
      }
      #(text, stored)
    }
  }
}

/// A failed capture still owns the child. Drain and acknowledge without
/// retaining output until the helper exits after its checked process-group
/// termination.
fn drain(worker: Worker, reason: String) -> Nil {
  case process.selector_receive_forever(worker_events(worker)) {
    Frame(_) -> {
      albedo_ports.command(worker.port, <<"ack">>)
      drain(worker, reason)
    }
    HelperExited(_) | PortExited(_) -> worker.failed(reason)
    OwnerDown -> {
      albedo_ports.close(worker.port)
      worker.failed("session owner stopped")
    }
    StopAsked -> {
      albedo_ports.command(worker.port, <<"stop">>)
      drain(worker, reason)
    }
    Ignored -> drain(worker, reason)
  }
}

fn filename_join(directory: String, name: String) -> String {
  albedo_file.join(directory, name)
}

fn filename_dirname(path: String) -> String {
  albedo_file.dirname(path)
}

/// A fork owns an independent retained copy, mapped by canonical row position.
/// A capture file is immutable once its command is attached to the
/// transcript, so the fork gets a second name for it rather than a copy.
pub fn copy_in(
  db: sqlight.Connection,
  source: String,
  branch: String,
  old: Int,
  new: Int,
) -> Result(Nil, String) {
  // The generated command copy binds positions as decimal text. Reject
  // values outside SQLite's integer range before CAST could clamp them.
  use <- bool.guard(
    old < -9_223_372_036_854_775_808
      || old > 9_223_372_036_854_775_807
      || new < -9_223_372_036_854_775_808
      || new > 9_223_372_036_854_775_807,
    Error("shell fork position is outside the SQLite integer range"),
  )
  use _ <- result.try(shell_commands_sql.copy_fork_command(
    db:,
    branch:,
    source:,
    new_position: int.to_string(new),
    old_position: int.to_string(old),
  ))
  use _ <- result.try(shell_commands_sql.copy_fork_output_chunks(
    db:,
    branch:,
    source:,
    old_position: Some(old),
  ))
  case capture_root(db) {
    None -> Ok(Nil)
    Some(root) -> {
      use ids <- result.try(shell_commands_sql.copied_capture_ids(
        db: db,
        session: source,
        history_seq: old,
      ))
      list.try_each(ids, fn(id) {
        let path = capture_path(root, source, id)
        case shell_capture.size(path) {
          Error("missing") -> Ok(Nil)
          Error(error) -> Error(error)
          Ok(_) -> shell_capture.link(path, capture_path(root, branch, id))
        }
      })
    }
  }
}
