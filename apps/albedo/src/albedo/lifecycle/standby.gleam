//// Standby policy: the sealed build it serves, its advertisement record,
//// the code it loads, whether a CLI's handover request fits the started VM,
//// the environment the daemon then runs with, the idle timeout, and the
//// flush marks in the relayed output. standby_handover.gleam owns the order
//// of those steps, the socket, the descriptor ports, the relay process and
//// the halts.

import albedo/lifecycle/boot_manifest
import albedo/lifecycle/build_identity
import albedo/platform/host/environment
import albedo_bytes/term
import albedo_clock
import albedo_env
import albedo_file
import albedo_file/info as file_info
import albedo_ports
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist
import gleam/erlang/port.{type Port}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const default_idle_seconds = 600

/// The digest of this build, when the builder sealed it and the seal matches
/// the tree. A standby serves only a sealed build.
pub fn sealed_digest() -> Result(String, Nil) {
  use app_dir <- result.try(build_identity.app_dir())
  use sealed <- result.try(build_identity.read_seal(app_dir))
  case build_identity.build_digest() == sealed {
    True -> Ok(sealed)
    False -> Error(Nil)
  }
}

/// Only this user reaches the socket. The CLI made `base` 0700, and the
/// standby checks it still is, owned by whoever owns `probe`, a file it
/// wrote.
pub fn owned(base: String, probe: String) -> Bool {
  case file_info.read_link(base), file_info.read(probe) {
    Ok(directory), Ok(file) ->
      directory.kind == file_info.Directory
      && directory.uid == file.uid
      && int.bitwise_and(directory.mode, 0o077) == 0
    _, _ -> False
  }
}

/// Whether another live standby already advertises this build in `record`.
pub fn live_record(record: String) -> Bool {
  case record_pid(record) {
    Ok(pid) -> alive(pid)
    Error(Nil) -> False
  }
}

/// The `pid` an advertisement record names.
pub fn record_pid(record: String) -> Result(Int, Nil) {
  use bytes <- result.try(albedo_file.read(record))
  use text <- result.try(bit_array.to_string(bytes))
  json.parse(text, decode.at(["pid"], decode.int))
  |> result.replace_error(Nil)
}

fn alive(pid: Int) -> Bool {
  let port =
    albedo_ports.open("/bin/sh", [
      albedo_ports.Args(["-c", "kill -0 " <> int.to_string(pid)]),
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
      albedo_ports.StderrToStdout,
    ])
  await_status(port, albedo_clock.monotonic_ms() + 5000)
}

fn await_status(port: Port, deadline: Int) -> Bool {
  case
    albedo_ports.next(port, int.max(0, deadline - albedo_clock.monotonic_ms()))
  {
    Ok(albedo_ports.Exited(status)) -> status == 0
    Ok(_) -> await_status(port, deadline)
    Error(Nil) -> False
  }
}

/// Advertise this standby: its pid, build and socket, written beside
/// `record` and renamed into place.
pub fn write_record(
  record: String,
  socket: String,
  digest: String,
  pid: String,
) -> Result(Nil, Nil) {
  use os_pid <- result.try(int.parse(pid))
  let body =
    json.object([
      #("pid", json.int(os_pid)),
      #("digest", json.string(digest)),
      #("socket", json.string(socket)),
    ])
    |> json.to_string
  let temporary = record <> "." <> pid
  use _ <- result.try(
    albedo_file.write(temporary, bit_array.from_string(body))
    |> result.replace_error(Nil),
  )
  albedo_file.move(temporary, record) |> result.replace_error(Nil)
}

/// Load the modules a ready daemon has loaded and those its post-ready warm
/// loads, both recorded by test/manual/record_boot_modules.py, so the daemon
/// that follows loads almost nothing before ready and ends up with the code a
/// cold one has. Loading runs no module code that could capture the
/// environment. Loading everything at once keeps about 30 MB more of the
/// loader's peak, and batches of eight take as long.
pub fn load_code() -> Nil {
  list.append(boot_manifest.ready(), boot_manifest.warm())
  |> list.unique
  |> list.sort(fn(left, right) {
    string.compare(atom.to_string(left), atom.to_string(right))
  })
  |> load_batches
}

fn load_batches(modules: List(Atom)) -> Nil {
  case modules {
    [] -> Nil
    _ -> {
      let #(batch, rest) = list.split(modules, 8)
      let _loaded = ensure_modules_loaded(batch)
      load_batches(rest)
    }
  }
}

/// How long a standby waits for a CLI, from `ALBEDO_STANDBY_IDLE` seconds.
pub fn idle_ms() -> Int {
  let seconds = case albedo_env.lookup("ALBEDO_STANDBY_IDLE") {
    Some(text) ->
      case int.parse(text) {
        Ok(seconds) if seconds > 0 -> seconds
        _ -> default_idle_seconds
      }
    None -> default_idle_seconds
  }
  seconds * 1000
}

type Request {
  Request(
    digest: String,
    max_fds: Dynamic,
    env: Dict(String, String),
    cwd: String,
  )
}

/// What the cold launch would have given the daemon, and its working
/// directory, or why the request differs in a way the started VM cannot
/// follow. `started` is this VM's environment before the handover, and
/// `launched` the one the CLI started this standby with, before the launcher
/// scripts changed it.
pub fn environment(
  request: Dynamic,
  digest: String,
  started: List(#(String, String)),
  launched: Dynamic,
) -> Result(#(List(#(String, String)), String), String) {
  let decoder = {
    use digest <- decode.field("digest", decode.string)
    use max_fds <- decode.field("max_fds", decode.dynamic)
    use env <- decode.field("env", decode.dict(decode.string, decode.string))
    use cwd <- decode.field("cwd", decode.string)
    decode.success(Request(digest:, max_fds:, env:, cwd:))
  }
  case decode.run(request, decoder) {
    Ok(request) if request.digest == digest ->
      case inspect_home(request.env), request.max_fds == max_fds() {
        False, _ -> Error("inspection needs the VM's -home")
        True, True -> {
          let current = dict.from_list(started)
          use launched <- result.try(
            decode.run(launched, decode.dict(decode.string, decode.string))
            |> result.replace_error("launch environment is not a string map"),
          )
          merge(request.env, current, launched)
          |> result.map(fn(environment) { #(environment, request.cwd) })
        }
        True, False -> Error("open file limit differs")
      }
    _ ->
      case decode.run(request, decode.at(["digest"], decode.dynamic)) {
        Ok(_) -> Error("build differs")
        Error(_) -> Error("malformed request")
      }
  }
}

/// The VM fixed its `-home` argument at start, and distribution reads the
/// cookie file there. Inspection must find it under the daemon's own HOME.
fn inspect_home(given: Dict(String, String)) -> Bool {
  use <- bool.guard(when: !dict.has_key(given, "ALBEDO_INSPECT"), return: True)
  let home = dict.get(given, "HOME") |> result.unwrap("")
  let expected = #(atom.create("ok"), [[charlist.from_string(home)]])
  init_argument(Home) == term.to_dynamic(expected)
}

fn max_fds() -> Dynamic {
  case check_io(CheckIo) {
    [first, ..] -> proplist_value(MaxFds, first)
    [] -> atom.to_dynamic(atom.create("undefined"))
  }
}

/// The environment a cold launch would have given the daemon, sorted by
/// name: `given` is the CLI's environment now, `launched` the one it started
/// this standby with, and `current` what the launcher scripts made of
/// `launched`. Each change the scripts made (a value left, prepended to,
/// added, or removed) is carried over to `given`; a change it cannot carry,
/// or an `ERL_` variable that differs, is an error naming the variable. The
/// launcher's values the bootstrap saved for the daemon's children are
/// `given`'s.
pub fn merge(
  given: Dict(String, String),
  current: Dict(String, String),
  launched: Dict(String, String),
) -> Result(List(#(String, String)), String) {
  let saved = case dict.has_key(current, "ALBEDO_CALLER_ENV") {
    True ->
      list.map(environment.launch_variables, fn(name) {
        "ALBEDO_CALLER_" <> name
      })
    False -> []
  }
  list.flatten([
    dict.keys(given),
    dict.keys(current),
    dict.keys(launched),
    saved,
  ])
  |> list.unique
  |> list.sort(string.compare)
  |> list.try_fold([], fn(kept, key) {
    case variable(key, given, current, launched) {
      Ok(Some(pair)) -> Ok([pair, ..kept])
      Ok(None) -> Ok(kept)
      Error(Nil) -> Error("environment differs: " <> key)
    }
  })
  |> result.map(list.reverse)
}

/// `given` is the CLI's environment now, `launched` the one it started this
/// standby with, and `current` what the launcher scripts made of `launched`.
fn variable(
  key: String,
  given: Dict(String, String),
  current: Dict(String, String),
  launched: Dict(String, String),
) -> Result(Option(#(String, String)), Nil) {
  case key {
    "ALBEDO_STANDBY_SERVE" | "ALBEDO_STANDBY_ENV" -> Ok(None)
    "ERL_" <> _ -> erl_variable(key, given, current, launched)
    "BINDIR" | "ROOTDIR" | "EMU" | "PROGNAME" -> Ok(keep(key, current))
    "ALBEDO_CALLER_" <> name ->
      case list.contains(environment.launch_variables, name) {
        True ->
          dict.get(given, name)
          |> option.from_result
          |> option.map(fn(value) { #(key, value) })
          |> Ok
        False -> reconcile_variable(key, given, current, launched)
      }
    _ -> reconcile_variable(key, given, current, launched)
  }
}

fn erl_variable(
  key: String,
  given: Dict(String, String),
  current: Dict(String, String),
  launched: Dict(String, String),
) -> Result(Option(#(String, String)), Nil) {
  use <- bool.guard(dict.get(given, key) != dict.get(launched, key), Error(Nil))
  Ok(keep(key, current))
}

fn reconcile_variable(
  key: String,
  given: Dict(String, String),
  current: Dict(String, String),
  launched: Dict(String, String),
) -> Result(Option(#(String, String)), Nil) {
  case dict.get(launched, key), dict.get(current, key), dict.get(given, key) {
    Ok(value), Ok(same), Ok(new) if same == value -> Ok(Some(#(key, new)))
    Ok(value), Ok(same), Error(Nil) if same == value -> Ok(None)
    Ok(value), Ok(changed), wanted ->
      reconcile_changed_variable(key, value, changed, wanted)
    Ok(_), Error(Nil), _ -> Ok(None)
    Error(Nil), Ok(added), Error(Nil) -> Ok(Some(#(key, added)))
    Error(Nil), Ok(_), Ok(_) -> Error(Nil)
    Error(Nil), Error(Nil), Ok(new) -> Ok(Some(#(key, new)))
    Error(Nil), Error(Nil), Error(Nil) -> Ok(None)
  }
}

fn reconcile_changed_variable(
  key: String,
  value: String,
  changed: String,
  wanted: Result(String, Nil),
) -> Result(Option(#(String, String)), Nil) {
  let prefix = byte_size(changed) - byte_size(value)
  let prepended =
    prefix > 0 && binary_part(changed, prefix, byte_size(value)) == value
  case prepended, wanted {
    True, Ok(new) -> Ok(Some(#(key, binary_part(changed, 0, prefix) <> new)))
    _, _ if wanted == Ok(value) -> Ok(Some(#(key, changed)))
    _, _ -> Error(Nil)
  }
}

fn keep(
  key: String,
  current: Dict(String, String),
) -> Option(#(String, String)) {
  case dict.get(current, key) {
    Ok(value) -> Some(#(key, value))
    Error(Nil) -> None
  }
}

fn byte_size(text: String) -> Int {
  bit_array.byte_size(bit_array.from_string(text))
}

// ---- flush marks ----------------------------------------------------------------

const token_bytes = 32

/// A run of relayed output, or a flush mark's token.
pub type Piece {
  Output(BitArray)
  Mark(BitArray)
}

/// The pieces of `data` up to its last complete flush mark, and the bytes
/// held back for the next read: a mark cut by a read boundary, or a tail
/// that could begin one.
pub fn split_marks(data: BitArray) -> #(List(Piece), BitArray) {
  split_loop(data, [])
}

fn split_loop(data: BitArray, pieces: List(Piece)) -> #(List(Piece), BitArray) {
  let mark = mark()
  let mark_size = bit_array.byte_size(mark)
  let size = bit_array.byte_size(data)
  let whole = mark_size + token_bytes + 1
  case decode.run(binary_match(data, mark), decode.at([0], decode.int)) {
    Ok(at) if size - at >= whole ->
      case data {
        <<
          before:bytes-size(at),
          _:bytes-size(mark_size),
          token:bytes-size(token_bytes),
          0,
          rest:bytes,
        >> -> split_loop(rest, [Mark(token), Output(before), ..pieces])
        // Output that only looks like a mark's start is output. Searching
        // resumes one byte on, so a real mark inside it is still found.
        <<start:bytes-size(at), byte, rest:bytes>> ->
          split_loop(rest, [Output(<<start:bits, byte>>), ..pieces])
        _ -> #(list.reverse([Output(data), ..pieces]), <<>>)
      }
    Ok(at) ->
      case data {
        <<before:bytes-size(at), held:bytes>> -> #(
          list.reverse([Output(before), ..pieces]),
          held,
        )
        _ -> #(list.reverse([Output(data), ..pieces]), <<>>)
      }
    Error(_) -> {
      let held = partial_mark(data, mark)
      let keep = size - held
      case data {
        <<before:bytes-size(keep), rest:bytes>> -> #(
          list.reverse([Output(before), ..pieces]),
          rest,
        )
        _ -> #(list.reverse([Output(data), ..pieces]), <<>>)
      }
    }
  }
}

/// How many trailing bytes could begin a mark.
fn partial_mark(data: BitArray, mark: BitArray) -> Int {
  let size = bit_array.byte_size(data)
  longest_prefix(data, mark, size, int.min(bit_array.byte_size(mark) - 1, size))
}

fn longest_prefix(
  data: BitArray,
  mark: BitArray,
  size: Int,
  length: Int,
) -> Int {
  use <- bool.guard(when: length <= 0, return: 0)
  case
    bit_array.slice(data, size - length, length)
    == bit_array.slice(mark, 0, length)
  {
    True -> length
    False -> longest_prefix(data, mark, size, length - 1)
  }
}

/// The flush mark's prefix. The daemon writes it, a token and a zero byte to
/// standard error. The relay answers the token's waiter once everything
/// before the mark is written.
pub fn mark() -> BitArray {
  <<0, "albedo-standby-flush ":utf8>>
}

type SystemInfoItem {
  CheckIo
}

type IoProperty {
  MaxFds
}

type InitArgument {
  Home
}

@external(erlang, "binary", "match")
fn binary_match(subject: BitArray, pattern: BitArray) -> Dynamic

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> String

@external(erlang, "erlang", "system_info")
fn check_io(item: SystemInfoItem) -> List(Dynamic)

@external(erlang, "proplists", "get_value")
fn proplist_value(key: IoProperty, list: Dynamic) -> Dynamic

@external(erlang, "init", "get_argument")
fn init_argument(name: InitArgument) -> Dynamic

@external(erlang, "code", "ensure_modules_loaded")
fn ensure_modules_loaded(modules: List(Atom)) -> Dynamic
