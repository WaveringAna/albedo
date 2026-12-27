//// Shell command capture files. Every function answers a readable reason
//// instead of raising: a POSIX error's name, such as `enospc`, `missing` for
//// a file that is not there, or the Erlang term of any other reason.

import albedo_file
import albedo_file/info as file_info
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/result

/// Write `bytes` at `offset`, creating the file (0600) and its directories
/// (0700).
pub fn write_at(
  path: String,
  offset: Int,
  bytes: BitArray,
) -> Result(Nil, String) {
  use _ <- result.try(ensure_directory(albedo_file.dirname(path)))
  use device <- result.try(open(path, [Read, Write, Raw, Binary]))
  let written = {
    use _ <- result.try(write_result(albedo_file.change_mode(path, 0o600)))
    checked(pwrite(device, offset, bytes))
  }
  let _closed = close(device)
  written
}

/// At most `length` bytes from `offset`.
pub fn read_at(
  path: String,
  offset: Int,
  length: Int,
) -> Result(BitArray, String) {
  case erlang_open(path, [Read, Raw, Binary]) {
    Error(reason) -> Error(missing_or(reason))
    Ok(device) -> {
      let answer = pread(device, offset, length)
      let _closed = close(device)
      case answer == atom.to_dynamic(atom.create("eof")) {
        True -> Ok(<<>>)
        False ->
          case decode.run(answer, decode.at([1], decode.bit_array)) {
            Ok(bytes) -> Ok(bytes)
            Error(_) -> Error(error_reason(answer))
          }
      }
    }
  }
}

pub fn size(path: String) -> Result(Int, String) {
  case file_info.read(path) {
    Ok(info) -> Ok(info.size)
    Error(file_info.Missing) -> Error("missing")
    Error(file_info.Unreadable(reason)) -> Error(atom.to_string(reason))
  }
}

/// The largest length up to `size` that does not end inside a UTF-8
/// sequence.
pub fn complete(path: String, size: Int) -> Result(Int, String) {
  let from = int.max(0, size - 3)
  use tail <- result.map(read_at(path, from, size - from))
  from + complete_length(tail)
}

/// The length of the longest prefix of `bytes` that does not end inside a
/// UTF-8 sequence that `bytes` cuts off.
pub fn complete_length(bytes: BitArray) -> Int {
  let length = bit_array.byte_size(bytes)
  complete_from(bytes, length, length - 1)
}

fn complete_from(bytes: BitArray, length: Int, at: Int) -> Int {
  use <- bool.guard(when: at < 0, return: length)
  let byte = binary_at(bytes, at)
  let width = case byte {
    _ if byte < 0x80 -> 1
    _ ->
      case
        int.bitwise_and(byte, 0xE0) == 0xC0,
        int.bitwise_and(byte, 0xF0) == 0xE0,
        int.bitwise_and(byte, 0xF8) == 0xF0
      {
        True, _, _ -> 2
        _, True, _ -> 3
        _, _, True -> 4
        _, _, _ -> 0
      }
  }
  case width {
    0 -> complete_from(bytes, length, at - 1)
    _ if at + width > length -> at
    _ -> length
  }
}

pub fn truncate(path: String, size: Int) -> Result(Nil, String) {
  use device <- result.try(open(path, [Read, Write, Raw, Binary]))
  let truncated = {
    use _ <- result.try(position(device, size) |> result.map_error(reason_text))
    use _ <- result.try(checked(erlang_truncate(device)))
    checked(sync_device(device))
  }
  let _closed = close(device)
  truncated
}

/// Flush the file's bytes, then its directory and the directory above, so
/// both its contents and its name survive a power loss. A missing file has
/// nothing to flush.
pub fn sync(path: String) -> Result(Nil, String) {
  use <- bool.guard(when: !albedo_file.is_regular(path), return: Ok(Nil))
  use device <- result.try(open(path, [Read, Raw]))
  let synced = checked(sync_device(device))
  let _closed = close(device)
  use _ <- result.try(synced)
  let directory = albedo_file.dirname(path)
  use _ <- result.try(sync_directory(directory))
  sync_directory(albedo_file.dirname(directory))
}

/// A second name for an immutable capture. The new name is made durable.
pub fn link(source: String, target: String) -> Result(Nil, String) {
  let directory = albedo_file.dirname(target)
  use _ <- result.try(ensure_directory(directory))
  use _ <- result.try(case albedo_file.remove(target) {
    Ok(Nil) -> Ok(Nil)
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("enoent") {
        True -> Ok(Nil)
        False -> Error(atom.to_string(reason))
      }
  })
  use _ <- result.try(write_result(albedo_file.make_link(source, target)))
  use _ <- result.try(sync_directory(directory))
  sync_directory(albedo_file.dirname(directory))
}

pub fn remove(path: String) -> Result(Nil, String) {
  case albedo_file.delete_tree(path) {
    Ok(Nil) -> Ok(Nil)
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("enoent") {
        True -> Ok(Nil)
        False -> Error(atom.to_string(reason))
      }
  }
}

/// Names in a directory. A missing directory has none.
pub fn entries(path: String) -> Result(List(String), String) {
  case file_info.list(path) {
    Ok(names) -> Ok(names)
    Error(file_info.Missing) -> Ok([])
    Error(file_info.Unreadable(reason)) -> Error(atom.to_string(reason))
  }
}

fn ensure_directory(directory: String) -> Result(Nil, String) {
  use <- bool.guard(albedo_file.is_directory(directory), Ok(Nil))
  use _ <- result.try(ensure_directory(albedo_file.dirname(directory)))
  case albedo_file.make_directory(directory) {
    Ok(Nil) -> write_result(albedo_file.change_mode(directory, 0o700))
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("eexist") {
        True -> Ok(Nil)
        False -> Error(atom.to_string(reason))
      }
  }
}

fn write_result(
  answer: Result(Nil, albedo_file.WriteError),
) -> Result(Nil, String) {
  result.map_error(answer, fn(err) { atom.to_string(err.reason) })
}

fn sync_directory(directory: String) -> Result(Nil, String) {
  albedo_file.sync_directory(directory)
  |> result.map_error(fn(failed) { atom.to_string(failed.error.reason) })
}

fn open(path: String, modes: List(Mode)) -> Result(Device, String) {
  erlang_open(path, modes) |> result.map_error(reason_text)
}

/// `ok`, or the reason of `{error, Reason}`.
fn checked(answer: Dynamic) -> Result(Nil, String) {
  use <- bool.guard(
    when: answer == atom.to_dynamic(atom.create("ok")),
    return: Ok(Nil),
  )
  Error(error_reason(answer))
}

fn error_reason(answer: Dynamic) -> String {
  case decode.run(answer, decode.at([1], decode.dynamic)) {
    Ok(reason) -> reason_text(reason)
    Error(_) -> reason_text(answer)
  }
}

fn missing_or(reason: Dynamic) -> String {
  use <- bool.guard(
    when: reason == atom.to_dynamic(atom.create("enoent")),
    return: "missing",
  )
  reason_text(reason)
}

fn reason_text(reason: Dynamic) -> String {
  case decode.run(reason, atom.decoder()) {
    Ok(name) -> atom.to_string(name)
    Error(_) -> albedo_protect.describe(reason)
  }
}

type Device

/// `file` options, as the atoms they compile to.
type Mode {
  Read
  Write
  Raw
  Binary
}

@external(erlang, "file", "open")
fn erlang_open(path: String, modes: List(Mode)) -> Result(Device, Dynamic)

@external(erlang, "file", "close")
fn close(device: Device) -> Dynamic

@external(erlang, "file", "pwrite")
fn pwrite(device: Device, offset: Int, bytes: BitArray) -> Dynamic

@external(erlang, "file", "pread")
fn pread(device: Device, offset: Int, length: Int) -> Dynamic

@external(erlang, "file", "position")
fn position(device: Device, at: Int) -> Result(Int, Dynamic)

@external(erlang, "file", "truncate")
fn erlang_truncate(device: Device) -> Dynamic

@external(erlang, "file", "sync")
fn sync_device(device: Device) -> Dynamic

@external(erlang, "binary", "at")
fn binary_at(bytes: BitArray, at: Int) -> Int
