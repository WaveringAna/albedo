//// WAL backfill on a connection of its own, apart from the connection that
//// commits. The writer turns SQLite's automatic checkpoint off and commits
//// with `synchronous=FULL`; this process copies committed frames into the
//// database once the WAL's current cycle holds 4 MiB or its oldest commit is
//// 30 seconds old, with a passive checkpoint that never waits on a reader or
//// the writer. It backfills once more and stops when it is closed or the
//// process that started it exits.

import albedo_clock
import albedo_env/log
import albedo_sqlite
import albedo_sqlite/generated/sql/checkpoint_sql
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/otp/actor
import gleam/result
import gleam/string
import sqlight

/// Backfill once the WAL's current cycle holds this much, so a page every
/// turn rewrites is copied into the database once per many turns.
const backfill_bytes = 4_194_304

/// Backfill commits at the latest this long after the first of them, scaled
/// by `albedo_clock.delay_ms` like the tick that checks it.
const backfill_age_ms = 30_000

const tick_ms = 1000

pub opaque type Checkpoint {
  Checkpoint(subject: Subject(Message), owner: process.Pid)
}

/// Result of one PASSIVE checkpoint. Frame counts describe the current
/// WAL cycle, not the number of frames copied by this attempt.
pub type Backfill {
  Full(log: Int)
  Partial(log: Int, checkpointed: Int)
  /// SQLite returned no usable frame counts, e.g. -1/-1 outside WAL mode.
  Unknown
  /// The checkpoint query failed.
  Failed
}

type Message {
  Tick
  Close(Subject(Result(Nil, String)))
  WriterStopped
}

type State {
  State(
    db: sqlight.Connection,
    self: Subject(Message),
    wal: String,
    observe: fn() -> fn(Backfill) -> Nil,
    /// `PRAGMA data_version` when last read: it changes when another
    /// connection commits.
    version: Int,
    /// When the oldest commit not yet backfilled was seen.
    pending_since: Result(Int, Nil),
    /// The WAL cycle and frame count at the last backfill.
    backfilled: #(BitArray, Int),
  )
}

/// The WAL's current cycle (its header salt), the frames written in it,
/// and the page size, read from the `-wal` file alone. Never open the `-shm`
/// file here: closing a descriptor of it drops every POSIX lock this
/// process's SQLite connections hold on it.
fn wal_frames(wal: String) -> Result(#(BitArray, Int, Int), Nil) {
  case open_file(wal, [Read, Raw, Binary]) {
    Ok(file) -> {
      let counted = count_frames(file)
      let _closed = close_file(file)
      counted
    }
    Error(_) -> Error(Nil)
  }
}

fn count_frames(file: File) -> Result(#(BitArray, Int, Int), Nil) {
  case read_at(file, 0, 32) {
    Ok(<<
      _:bytes-size(8),
      page:size(32),
      _:bytes-size(4),
      salt:bytes-size(8),
      _:bytes,
    >>)
      if page > 0
    -> {
      use size <- result.try(
        file_position(file, Eof) |> result.replace_error(Nil),
      )
      let frame = 24 + page
      let max = int.max(0, { size - 32 } / frame)
      Ok(#(salt, last_frame(file, salt, frame, 0, max), page))
    }
    _ -> Error(Nil)
  }
}

/// Frames `0..low-1` carry `salt`; find how many of `0..high-1` do. A
/// restarted WAL overwrites from the start, so a cycle's frames are a prefix
/// and each step reads one frame header's salt.
fn last_frame(
  file: File,
  salt: BitArray,
  frame: Int,
  low: Int,
  high: Int,
) -> Int {
  use <- bool.guard(when: low >= high, return: low)
  let middle = { low + high } / 2
  case read_at(file, 32 + middle * frame + 8, 8) {
    Ok(found) if found == salt -> last_frame(file, salt, frame, middle + 1, high)
    _ -> last_frame(file, salt, frame, low, middle)
  }
}

/// The bytes `file:pread` answers, or `Error(Nil)` at EOF or on failure.
fn read_at(file: File, at: Int, size: Int) -> Result(BitArray, Nil) {
  pread(file, at, size)
  |> decode.run({
    use tag <- decode.field(0, atom.decoder())
    use bytes <- decode.field(1, decode.bit_array)
    case tag == atom.create("ok") {
      True -> decode.success(bytes)
      False -> decode.failure(bytes, "ok")
    }
  })
  |> result.replace_error(Nil)
}

type File

/// `file:open` modes, which these constructors spell as Erlang atoms.
type Mode {
  Read
  Raw
  Binary
}

type Location {
  Eof
}

@external(erlang, "file", "open")
fn open_file(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "close")
fn close_file(file: File) -> Dynamic

@external(erlang, "file", "pread")
fn pread(file: File, at: Int, size: Int) -> Dynamic

@external(erlang, "file", "position")
fn file_position(file: File, location: Location) -> Result(Int, Dynamic)

/// Start the checkpointer for the calling process, which writes the database.
/// `uri` opens the database read-write; `path` is its file, beside which
/// SQLite keeps the `-wal` file. Nothing here opens the `-shm` file: closing
/// any descriptor of it would drop the POSIX locks this VM's SQLite
/// connections hold on it, and another process would then rebuild it under
/// their memory maps, which kills the VM with SIGBUS. A connection that cannot
/// be opened or configured is `actor.InitFailed` with SQLite's message.
pub fn start(
  uri: String,
  path: String,
) -> Result(Checkpoint, actor.StartError) {
  start_observed(uri, path, fn() { fn(_) { Nil } })
}

/// Like `start`, calling `observe()` just before each PASSIVE query and its
/// returned function on the result, including the final attempt on shutdown.
/// Both run on the checkpointer and must not block, raise or access SQLite.
pub fn start_observed(
  uri: String,
  path: String,
  observe: fn() -> fn(Backfill) -> Nil,
) -> Result(Checkpoint, actor.StartError) {
  let writer = process.self()
  actor.new_with_initialiser(60_000, fn(self) {
    use db <- result.try(sqlight.open(uri) |> result.map_error(string.inspect))
    case checkpoint_sql.configure(db:) {
      Error(error) -> {
        let _closed = albedo_sqlite.close(db)
        Error(error)
      }
      Ok(_) -> {
        let _timer = albedo_clock.send_after(self, tick_ms, Tick)
        let wal = path <> "-wal"
        let state =
          State(db, self, wal, observe, data_version(db), Error(Nil), #(<<>>, 0))
        Ok(
          actor.initialised(state)
          |> actor.selecting(
            process.new_selector()
            |> process.select(self)
            |> process.select_specific_monitor(process.monitor(writer), fn(_) {
              WriterStopped
            }),
          )
          |> actor.returning(Checkpoint(self, process.self())),
        )
      }
    }
  })
  |> actor.on_message(handle_message)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    Tick -> {
      let state = tick(state)
      let _timer = albedo_clock.send_after(state.self, tick_ms, Tick)
      actor.continue(state)
    }
    Close(reply) -> {
      let _backfilled = backfill(state)
      process.send(
        reply,
        albedo_sqlite.close(state.db) |> result.map_error(string.inspect),
      )
      actor.stop()
    }
    WriterStopped -> {
      let _backfilled = backfill(state)
      let _closed = albedo_sqlite.close(state.db)
      actor.stop()
    }
  }
}

/// Backfills commits once the WAL's current cycle holds `backfill_bytes` or
/// the oldest of them is `backfill_age_ms` old. Every commit already synced
/// the WAL, so waiting costs no durability.
fn tick(state: State) -> State {
  let at = albedo_clock.monotonic_ms()
  let version = data_version(state.db)
  let pending_since = case state.pending_since, version == state.version {
    Ok(since), _ -> Ok(since)
    Error(Nil), True -> Error(Nil)
    Error(Nil), False -> Ok(at)
  }
  let waiting = State(..state, version:, pending_since:)
  case pending_since {
    // No commit since the last backfill: an idle daemon leaves the WAL alone.
    Error(Nil) -> waiting
    Ok(since) -> {
      let cycle = wal_frames(state.wal)
      let over = cycle_over_size_bound(cycle, state.backfilled)
      let due = at - since >= albedo_clock.delay_ms(backfill_age_ms) || over
      use <- bool.guard(when: !due || !backfill(state), return: waiting)
      State(..waiting, pending_since: Error(Nil), backfilled: case cycle {
        Ok(#(salt, frames, _)) -> #(salt, frames)
        Error(Nil) -> state.backfilled
      })
    }
  }
}

// Over the size bound, a cycle keeps being backfilled while it gains
// frames: a reader that kept the writer from restarting the WAL after the
// last backfill must not leave it growing until the age bound.
fn cycle_over_size_bound(
  cycle: Result(#(BitArray, Int, Int), Nil),
  backfilled: #(BitArray, Int),
) -> Bool {
  case cycle, backfilled {
    Ok(#(salt, frames, page)), #(last, done) if salt == last ->
      frames > done && frames * page >= backfill_bytes
    Ok(#(_, frames, page)), _ -> frames * page >= backfill_bytes
    Error(Nil), _ -> False
  }
}

fn data_version(db: sqlight.Connection) -> Int {
  case checkpoint_sql.data_version(db:) {
    Ok([version]) -> version
    _ -> -1
  }
}

/// Whether every WAL frame reached the database. PASSIVE never waits for a
/// reader or writer lock, so a pinned reader leaves frames for a later tick
/// instead of blocking commits.
fn backfill(state: State) -> Bool {
  let finish = state.observe()
  case checkpoint_sql.backfill(db: state.db) {
    Ok([row]) -> {
      finish(outcome(row))
      // Preserve the retry decision even when counts are unavailable.
      row.log == row.checkpointed
    }
    Ok(_) -> {
      finish(Unknown)
      False
    }
    Error(error) -> {
      finish(Failed)
      log.warning("albedo_sqlite checkpoint: " <> error)
      False
    }
  }
}

fn outcome(row: checkpoint_sql.BackfillRow) -> Backfill {
  case row {
    checkpoint_sql.BackfillRow(0, frames, done) if done >= 0 && done == frames ->
      Full(frames)
    checkpoint_sql.BackfillRow(0, frames, done) if done >= 0 && done < frames ->
      Partial(frames, done)
    _ -> Unknown
  }
}

/// The checkpointer's process, for a caller that monitors it.
pub fn owner(checkpoint: Checkpoint) -> process.Pid {
  checkpoint.owner
}

/// Backfill what is left, close the connection, and stop. The connection is
/// closed when this returns, or the error says SQLite refused the close.
pub fn close(checkpoint: Checkpoint) -> Result(Nil, String) {
  let reply = process.new_subject()
  process.send(checkpoint.subject, Close(reply))
  process.receive_forever(reply)
}
