//// Transfer staging on disk: bounded copies, digests, resumable appends, free
//// space, the home's identity, and one worker per transfer.
////
//// Errors name the path and the posix reason, as in `"/path: enoent"`.

import albedo_bytes
import albedo_bytes/digest
import albedo_bytes/term
import albedo_file
import albedo_file/info
import albedo_ports
import albedo_process
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

const chunk = 524_288

type Device

/// `file:open` modes, spelled as the atoms they encode.
type Mode {
  Read
  Write
  Exclusive
  Raw
  Binary
}

/// What `file:read` answered.
type Chunk {
  Bytes(BitArray)
  Eof
  Failed(Dynamic)
}

/// The names of the regular files directly in `directory`, sorted. A missing
/// directory has none.
pub fn regular_files(directory: String) -> Result(List(String), String) {
  case info.read_link(directory) {
    Error(info.Missing) -> Ok([])
    Error(error) ->
      Error(directory <> ": " <> atom.to_string(info.reason(error)))
    Ok(info.Info(kind: info.Directory, ..)) ->
      info.list(directory)
      |> result.map_error(fn(error) {
        directory <> ": " <> atom.to_string(info.reason(error))
      })
      |> result.map(fn(names) {
        names
        |> list.filter(fn(name) {
          is_regular(albedo_file.join(directory, name))
        })
        |> term.sort
      })
    Ok(_) -> Error(directory <> " is not a directory")
  }
}

/// Whether `path` itself is a regular file. A symbolic link is not.
pub fn is_regular(path: String) -> Bool {
  case info.read_link(path) {
    Ok(info.Info(kind: info.Regular, ..)) -> True
    _ -> False
  }
}

/// Copy `source` to a new private file `target`, hashing as it goes, and
/// answer its size and SHA-256. A copy past `max_bytes` fails and removes
/// `target`.
pub fn copy_file(
  source: String,
  target: String,
  max_bytes: Int,
) -> Result(#(Int, String), String) {
  case open(source, [Read, Raw, Binary]) {
    Error(reason) -> Error(reason_text(source, reason))
    Ok(input) -> {
      let copied = copy_to_target(input, target, max_bytes)
      let _closed = close(input)
      copied
    }
  }
}

fn copy_to_target(
  input: Device,
  target: String,
  max_bytes: Int,
) -> Result(#(Int, String), String) {
  case open(target, [Write, Exclusive, Raw, Binary]) {
    Error(reason) -> Error(reason_text(target, reason))
    Ok(output) -> {
      let copied = case albedo_file.change_mode(target, 0o600) {
        Ok(Nil) ->
          copy(input, output, crypto.new_hasher(crypto.Sha256), 0, max_bytes)
        Error(_) -> Error("transfer copy failed")
      }
      let _closed = close(output)
      case copied {
        Ok(result) -> Ok(result)
        Error(reason) -> {
          albedo_file.delete(target)
          Error(reason)
        }
      }
    }
  }
}

fn copy(
  input: Device,
  output: Device,
  hasher: crypto.Hasher,
  bytes: Int,
  max: Int,
) -> Result(#(Int, String), String) {
  case read(input) {
    Eof ->
      case is_ok(sync(output)) {
        True -> Ok(#(bytes, digest.hex(crypto.digest(hasher))))
        False -> Error("transfer copy failed")
      }
    Bytes(data) ->
      case bytes + bit_array.byte_size(data) > max {
        True -> Error("file is larger than its transfer allows")
        False -> {
          let written = write(output, data)
          case is_ok(written) {
            True ->
              copy(
                input,
                output,
                crypto.hash_chunk(hasher, data),
                bytes + bit_array.byte_size(data),
                max,
              )
            False -> Error(reason_text("transfer file", error_reason(written)))
          }
        }
      }
    Failed(reason) -> Error(reason_text("transfer file", reason))
  }
}

/// Write `bytes` to a new private file `target`, synced, and answer its size
/// and SHA-256.
pub fn write_file(
  target: String,
  bytes: BitArray,
) -> Result(#(Int, String), String) {
  case open(target, [Write, Exclusive, Raw, Binary]) {
    Error(reason) -> Error(reason_text(target, reason))
    Ok(output) -> {
      let written =
        result.is_ok(albedo_file.change_mode(target, 0o600))
        && is_ok(write(output, bytes))
        && is_ok(sync(output))
      let _closed = close(output)
      use <- bool.guard(
        when: !written,
        return: Error("transfer file not written"),
      )
      Ok(#(
        bit_array.byte_size(bytes),
        digest.hex(crypto.hash(crypto.Sha256, bytes)),
      ))
    }
  }
}

/// The SHA-256 of the file at `path`, in lowercase hex.
pub fn digest(path: String) -> Result(String, String) {
  case open(path, [Read, Raw, Binary]) {
    Error(reason) -> Error(reason_text(path, reason))
    Ok(input) -> {
      let hashed = hash(input, crypto.new_hasher(crypto.Sha256))
      let _closed = close(input)
      result.map_error(hashed, reason_text(path, _))
    }
  }
}

fn hash(input: Device, hasher: crypto.Hasher) -> Result(String, Dynamic) {
  case read(input) {
    Eof -> Ok(digest.hex(crypto.digest(hasher)))
    Bytes(data) -> hash(input, crypto.hash_chunk(hasher, data))
    Failed(reason) -> Error(reason)
  }
}

/// Why appending to a staged partial file failed: a client conflict or local
/// disk storage error.
pub type AppendError {
  Conflict(String)
  Storage(String)
}

/// Write `bytes` at `offset` of a partial file no longer than `limit`, and
/// answer the file's new length. A repeat of bytes already there is accepted.
/// A gap or different bytes are not.
pub fn append_at(
  path: String,
  offset: Int,
  bytes: BitArray,
  limit: Int,
) -> Result(Int, AppendError) {
  use size <- result.try(case info.read(path) {
    Ok(found) -> Ok(found.size)
    Error(info.Missing) -> Ok(0)
    Error(info.Unreadable(_)) -> Error(Storage("partial file not readable"))
  })
  let length = bit_array.byte_size(bytes)
  let end = offset + length
  case offset < 0, end > limit, offset > size {
    True, _, _ -> Error(Conflict("offset is negative"))
    _, True, _ -> Error(Conflict("chunk runs past the segment's length"))
    _, _, True ->
      Error(Conflict("chunk leaves a gap; resume at " <> int.to_string(size)))
    _, _, _ -> {
      let overlap = int.min(size - offset, length)
      use _ <- result.try(check_overlap(path, offset, bytes, overlap))
      use <- bool.guard(end <= size, Ok(size))
      use suffix <- result.try(
        bit_array.slice(bytes, overlap, length - overlap)
        |> result.replace_error(Storage("partial file slice failed")),
      )
      use output <- result.try(
        open(path, [Read, Write, Raw, Binary])
        |> result.replace_error(Storage("partial file not writable")),
      )
      case size == 0 {
        True -> {
          let _chm = albedo_file.change_mode(path, 0o600)
          Nil
        }
        False -> Nil
      }
      let stored =
        is_ok(pwrite(output, size, suffix)) && is_ok(datasync(output))
      let _closed = close(output)
      use <- bool.guard(
        when: !stored,
        return: Error(Storage("partial file not written")),
      )
      Ok(end)
    }
  }
}

fn check_overlap(
  path: String,
  offset: Int,
  bytes: BitArray,
  overlap: Int,
) -> Result(Nil, AppendError) {
  use <- bool.guard(overlap == 0, Ok(Nil))
  use prefix <- result.try(
    bit_array.slice(bytes, 0, overlap)
    |> result.replace_error(Storage("partial file slice failed")),
  )
  use input <- result.try(
    open(path, [Read, Raw, Binary])
    |> result.replace_error(Storage("partial file not readable")),
  )
  let held = pread(input, offset, overlap)
  let _closed = close(input)
  case decode.run(held, ok_bytes()) {
    Ok(found) if found == prefix -> Ok(Nil)
    _ -> Error(Conflict("chunk differs from bytes already received"))
  }
}

/// The size of the file at `path`, or 0 when it cannot be read.
pub fn file_size(path: String) -> Int {
  case info.read(path) {
    Ok(found) -> found.size
    Error(_) -> 0
  }
}

/// Free bytes on the filesystem holding `path`, from df's POSIX output.
pub fn free_bytes(path: String) -> Result(Int, String) {
  case albedo_ports.find_executable("df") {
    Error(Nil) -> Error("df is not on PATH")
    Ok(df) -> {
      let port =
        albedo_ports.open(df, [
          albedo_ports.Args(["-Pk", path]),
          albedo_ports.ExitStatus,
          albedo_ports.Binary,
          albedo_ports.StderrToStdout,
        ])
      case albedo_ports.collect(port, 10_000) {
        Ok(#(0, output)) -> free_line(output)
        Ok(#(_, output)) -> Error(string.trim(bytes_text(output)))
        Error(Nil) -> Error("df did not answer")
      }
    }
  }
}

fn free_line(output: BitArray) -> Result(Int, String) {
  let lines =
    split_bytes(output, <<"\n">>, [
      Global,
      TrimAll,
    ])
  case lines {
    [_, line, ..] ->
      case lexemes(line, charlist.from_string(" ")) {
        [_, _, _, available, ..] ->
          int.parse(available)
          |> result.map(fn(kibibytes) { kibibytes * 1024 })
          |> result.replace_error("df answered a non-numeric size")
        _ -> Error("df answered an unexpected line")
      }
    _ -> Error("df answered nothing")
  }
}

/// This home's durable identity, made once. Two first callers at once each
/// write their own candidate and link it into place. The one that loses reads
/// the winner's.
pub fn identity(home: String) -> Result(String, String) {
  let path = albedo_file.join(home, "identity")
  case albedo_file.read_detailed(path) {
    Ok(bytes) ->
      albedo_bytes.utf8(bytes)
      |> result.map(string.trim)
      |> result.replace_error(path <> ": invalid utf-8")
    Error(info.Unreadable(reason)) ->
      Error(path <> ": " <> atom.to_string(reason))
    Error(info.Missing) -> {
      let id = digest.hex(crypto.strong_random_bytes(16))
      let partial = path <> "." <> id
      use _ <- result.try(
        albedo_file.write_synced(partial, bit_array.from_string(id))
        |> result.replace_error("identity candidate not written"),
      )
      let linked = albedo_file.make_link(partial, path)
      albedo_file.delete(partial)
      case linked {
        Ok(Nil) -> Ok(id)
        Error(albedo_file.WriteError(reason:)) ->
          case reason == atom.create("eexist") {
            True -> identity(home)
            False -> Error(path <> ": " <> atom.to_string(reason))
          }
      }
    }
  }
}

/// Remove `path` and everything below it. A missing path is already removed.
pub fn remove_tree(path: String) -> Result(Nil, String) {
  case albedo_file.delete_tree(path) {
    Ok(Nil) -> Ok(Nil)
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("enoent") {
        True -> Ok(Nil)
        False -> Error(path <> ": " <> atom.to_string(reason))
      }
  }
}

/// Make `path` and its parents. Staging holds session rows and secrets, so
/// every directory up to `transfers` is made private to the owner.
pub fn ensure_dir(path: String) -> Result(Nil, String) {
  case albedo_file.ensure_directory(path) {
    Ok(Nil) -> private_dirs(path)
    Error(albedo_file.WriteError(reason:)) ->
      Error(path <> ": " <> atom.to_string(reason))
  }
}

fn private_dirs(path: String) -> Result(Nil, String) {
  let parent = albedo_file.dirname(path)
  use _ <- result.try(
    albedo_file.change_mode(path, 0o700)
    |> result.replace_error("staging directory mode not set"),
  )
  use <- bool.guard(
    when: albedo_file.basename(path) == "transfers" || parent == path,
    return: Ok(Nil),
  )
  private_dirs(parent)
}

/// Make the file at `path` readable and writable by its owner alone.
pub fn private(path: String) -> Result(Nil, String) {
  albedo_file.change_mode(path, 0o600)
  |> result.map_error(fn(err) { path <> ": " <> atom.to_string(err.reason) })
}

/// Rename `from` to `to`.
pub fn rename(from: String, to: String) -> Result(Nil, String) {
  albedo_file.move(from, to)
  |> result.map_error(fn(err) { from <> ": " <> atom.to_string(err.reason) })
}

/// Copy `from` to `to` through a temporary name, unless `to` already exists.
/// An install that resumes after a crash repeats nothing it finished.
pub fn install_file(from: String, to: String) -> Result(Nil, String) {
  use <- bool.guard(when: is_regular(to), return: Ok(Nil))
  let partial = to <> ".part"
  albedo_file.delete(partial)
  case albedo_file.make_parent(to) {
    Ok(Nil) ->
      copy_file(from, partial, 9_223_372_036_854_775_807)
      |> result.try(fn(_) { rename(partial, to) })
    Error(albedo_file.WriteError(reason:)) ->
      Error(to <> ": " <> atom.to_string(reason))
  }
}

// ---- one worker per transfer -------------------------------------------------

/// The global name `{albedo_transfer, Key}` a running worker holds.
type WorkerName {
  AlbedoTransfer(key: String)
}

/// The messages of the worker protocol, as `{Tag, Pid}` records.
type Signal {
  Go(Pid)
  Stop(Pid)
  Wake(Pid)
  Acked(Pid)
}

/// Run `work` in a new process unless one already runs for `key`, and answer
/// whether this call started it. A call that finds one running wakes it, and
/// the worker runs `work` again once it returns, so a wake that lands after
/// the worker's last read is not lost. The worker leaves the name before it
/// looks for wakes. A wake it never saw, because it exited between the
/// caller's look-up and send, is run again by the caller's watcher.
pub fn run_once(key: String, work: fn() -> Nil) -> Bool {
  let parent = process.self()
  let pid =
    process.spawn_unlinked(fn() {
      let start =
        process.new_selector()
        |> process.select_record(atom.create("go"), 1, fn(_) { True })
        |> process.select_record(atom.create("stop"), 1, fn(_) { False })
      case process.selector_receive_forever(start) {
        True -> worker(key, work)
        False -> Nil
      }
    })
  case register_name(AlbedoTransfer(key), pid) == atom.create("yes") {
    True -> {
      send(pid, Go(parent))
      True
    }
    False -> {
      send(pid, Stop(parent))
      wake(key, work)
      False
    }
  }
}

fn worker(key: String, work: fn() -> Nil) -> Nil {
  work()
  let _unregistered = unregister_name(AlbedoTransfer(key))
  case collect_wakes([]) {
    [] -> Nil
    wakers -> {
      let again = register_name(AlbedoTransfer(key), process.self())
      list.each(wakers, fn(waker) { send(waker, Acked(process.self())) })
      case again == atom.create("yes") {
        True -> worker(key, work)
        False -> Nil
      }
    }
  }
}

fn collect_wakes(wakers: List(Pid)) -> List(Pid) {
  let wakes =
    process.new_selector()
    |> process.select_record(atom.create("wake"), 1, signal_pid)
  case process.selector_receive(wakes, 0) {
    Ok(Ok(waker)) -> collect_wakes([waker, ..wakers])
    Ok(Error(Nil)) -> collect_wakes(wakers)
    Error(Nil) -> wakers
  }
}

fn wake(key: String, work: fn() -> Nil) -> Nil {
  process.spawn_unlinked(fn() {
    case
      whereis_name(AlbedoTransfer(key))
      |> decode.run(albedo_process.pid_decoder())
    {
      Error(_) -> {
        let _started = run_once(key, work)
        Nil
      }
      Ok(running) -> {
        let monitor = process.monitor(running)
        send(running, Wake(process.self()))
        await_ack(key, work, running, monitor)
      }
    }
  })
  Nil
}

fn await_ack(
  key: String,
  work: fn() -> Nil,
  running: Pid,
  monitor: process.Monitor,
) -> Nil {
  let outcome =
    process.new_selector()
    |> process.select_record(atom.create("acked"), 1, fn(message) {
      case signal_pid(message) == Ok(running) {
        True -> AckedByWorker
        False -> AckedByOther
      }
    })
    |> process.select_specific_monitor(monitor, fn(_) { WorkerDown })
  case process.selector_receive_forever(outcome) {
    AckedByWorker -> process.demonitor_process(monitor)
    AckedByOther -> await_ack(key, work, running, monitor)
    WorkerDown -> {
      let _restarted = run_once(key, work)
      Nil
    }
  }
}

type AckOutcome {
  AckedByWorker
  AckedByOther
  WorkerDown
}

fn signal_pid(message: Dynamic) -> Result(Pid, Nil) {
  decode.run(message, decode.at([1], albedo_process.pid_decoder()))
  |> result.replace_error(Nil)
}

// ---- helpers -------------------------------------------------------------------

fn reason_text(path: String, reason: Dynamic) -> String {
  path <> ": " <> atom_to_binary(reason)
}

fn is_ok(answer: Dynamic) -> Bool {
  answer == atom.to_dynamic(atom.create("ok"))
}

/// `Reason` of `{error, Reason}`.
fn error_reason(answer: Dynamic) -> Dynamic {
  decode.run(answer, decode.at([1], decode.dynamic))
  |> result.unwrap(answer)
}

fn read(device: Device) -> Chunk {
  let answer = read_device(device, chunk)
  case decode.run(answer, ok_bytes()) {
    Ok(bytes) -> Bytes(bytes)
    Error(_) ->
      case answer == atom.to_dynamic(atom.create("eof")) {
        True -> Eof
        False -> Failed(error_reason(answer))
      }
  }
}

/// `{ok, Bytes}`.
fn ok_bytes() -> decode.Decoder(BitArray) {
  use tag <- decode.field(0, atom.decoder())
  use bytes <- decode.field(1, decode.bit_array)
  case atom.to_string(tag) {
    "ok" -> decode.success(bytes)
    _ -> decode.failure(bytes, "ok")
  }
}

fn bytes_text(bytes: BitArray) -> String {
  albedo_bytes.utf8_lossy(bytes)
}

type SplitOption {
  Global
  TrimAll
}

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(Device, Dynamic)

@external(erlang, "file", "close")
fn close(device: Device) -> Dynamic

@external(erlang, "file", "read")
fn read_device(device: Device, size: Int) -> Dynamic

@external(erlang, "file", "write")
fn write(device: Device, bytes: BitArray) -> Dynamic

@external(erlang, "file", "pread")
fn pread(device: Device, offset: Int, size: Int) -> Dynamic

@external(erlang, "file", "pwrite")
fn pwrite(device: Device, offset: Int, bytes: BitArray) -> Dynamic

@external(erlang, "file", "sync")
fn sync(device: Device) -> Dynamic

@external(erlang, "file", "datasync")
fn datasync(device: Device) -> Dynamic

@external(erlang, "erlang", "atom_to_binary")
fn atom_to_binary(reason: Dynamic) -> String

@external(erlang, "binary", "split")
fn split_bytes(
  bytes: BitArray,
  pattern: BitArray,
  options: List(SplitOption),
) -> List(BitArray)

@external(erlang, "string", "lexemes")
fn lexemes(line: BitArray, separators: Charlist) -> List(String)

@external(erlang, "global", "register_name")
fn register_name(name: WorkerName, pid: Pid) -> Atom

@external(erlang, "global", "unregister_name")
fn unregister_name(name: WorkerName) -> Dynamic

@external(erlang, "global", "whereis_name")
fn whereis_name(name: WorkerName) -> Dynamic

@external(erlang, "erlang", "send")
fn send(pid: Pid, message: Signal) -> Signal
