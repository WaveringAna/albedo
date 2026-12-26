//// Files written and read in pieces: a private file written chunk by chunk,
//// and a file folded over or hashed in bounded chunks. A raw descriptor
//// belongs to the process that opens it, so only that process may use its
//// writer.

import albedo_file.{type WriteError, WriteError}
import albedo_file/info
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/result
import gleam/string

/// An open file this process appends to.
pub opaque type Writer {
  Writer(file: File)
}

/// Bytes read per chunk by `sha256` and `chunks`.
const chunk_bytes = 1_048_576

/// Creates `path`, which must not exist yet, mode 0600 before any byte is
/// written, and opens it for appending.
pub fn create(path: String) -> Result(Writer, WriteError) {
  use file <- result.try(
    open_file(path, [Write, Binary, Raw, Exclusive])
    |> result.map_error(write_error),
  )
  case albedo_file.change_mode(path, 0o600) {
    Ok(Nil) -> Ok(Writer(file))
    Error(error) -> {
      let _closed = close_file(file)
      albedo_file.delete(path)
      Error(error)
    }
  }
}

pub fn write(writer: Writer, bytes: BitArray) -> Result(Nil, WriteError) {
  posix(write_file(writer.file, bytes))
}

/// Flushes the file to disk.
pub fn sync(writer: Writer) -> Result(Nil, WriteError) {
  posix(sync_file(writer.file))
}

pub fn close(writer: Writer) -> Nil {
  let _closed = close_file(writer.file)
  Nil
}

/// The size of the regular file at `path`, in bytes.
pub fn size(path: String) -> Result(Int, Nil) {
  case info.read(path) {
    Ok(info) if info.kind == info.Regular -> Ok(info.size)
    _ -> Error(Nil)
  }
}

/// Folds `step` over the file's bytes in chunks of at most `chunk_bytes`
/// from `offset`, until the end or until `step` answers `Error`.
pub fn chunks(
  path: String,
  offset: Int,
  acc: a,
  step: fn(a, BitArray) -> Result(a, e),
) -> Result(Result(a, e), Nil) {
  case albedo_file.read_range(path, offset, chunk_bytes) {
    Error(_) -> Error(Nil)
    Ok(<<>>) -> Ok(Ok(acc))
    Ok(bytes) ->
      case step(acc, bytes) {
        Error(stop) -> Ok(Error(stop))
        Ok(acc) -> chunks(path, offset + bit_array.byte_size(bytes), acc, step)
      }
  }
}

/// The lowercase hex SHA-256 of the file, read in bounded chunks.
pub fn sha256(path: String) -> Result(String, Nil) {
  use outcome <- result.try(
    chunks(path, 0, hash_init(Sha256), fn(hasher, bytes) {
      Ok(hash_update(hasher, bytes))
    }),
  )
  use hasher <- result.map(outcome)
  string.lowercase(bit_array.base16_encode(hash_final(hasher)))
}

fn posix(outcome: Dynamic) -> Result(Nil, WriteError) {
  use <- bool.guard(outcome == atom.to_dynamic(atom.create("ok")), Ok(Nil))
  decode.run(outcome, decode.at([1], decode.dynamic))
  |> result.unwrap(outcome)
  |> write_error
  |> Error
}

fn write_error(reason: Dynamic) -> WriteError {
  WriteError(
    decode.run(reason, atom.decoder())
    |> result.unwrap(atom.create("unknown")),
  )
}

type File

type HashState

type Algorithm {
  Sha256
}

@external(erlang, "crypto", "hash_init")
fn hash_init(algorithm: Algorithm) -> HashState

@external(erlang, "crypto", "hash_update")
fn hash_update(state: HashState, bytes: BitArray) -> HashState

@external(erlang, "crypto", "hash_final")
fn hash_final(state: HashState) -> BitArray

/// `file:open` modes, which these constructors spell as Erlang atoms.
type Mode {
  Write
  Binary
  Raw
  Exclusive
}

@external(erlang, "file", "open")
fn open_file(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "close")
fn close_file(file: File) -> Dynamic

@external(erlang, "file", "write")
fn write_file(file: File, bytes: BitArray) -> Dynamic

@external(erlang, "file", "sync")
fn sync_file(file: File) -> Dynamic
