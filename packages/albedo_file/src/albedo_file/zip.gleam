//// A ZIP archive of whole files, stored without compression, written and
//// read in bounded chunks so no entry is ever held in memory. Each entry's
//// CRC-32 and size are read in a first pass, so its local header carries
//// the real values and no data descriptor follows. Times are fixed at
//// 1980-01-01, so the same files always make the same archive bytes.

import albedo_file
import albedo_file/stream
import gleam/bit_array
import gleam/list
import gleam/result
import gleam/string

/// One entry: its name inside the archive and the file whose bytes it holds.
/// Names are the caller's own constants, never a path a user chose.
pub type Entry {
  Entry(name: String, source: String)
}

pub type Error {
  /// A source could not be read.
  Unreadable(name: String)
  /// A source or the archive passed the classic format's 4 GiB bound.
  TooLarge
  /// A name is empty, not ASCII, or names a directory or a parent.
  InvalidName(name: String)
  /// The archive could not be written.
  WriteFailed(albedo_file.WriteError)
}

const limit = 4_294_967_295

/// Writes `entries`, in order, to `archive`, which must not exist yet.
pub fn store(archive: String, entries: List(Entry)) -> Result(Nil, Error) {
  use _ <- result.try(list.try_each(entries, valid_name))
  use writer <- result.try(
    stream.create(archive) |> result.map_error(WriteFailed),
  )
  let written = {
    use central <- result.try(
      list.try_fold(entries, #(0, []), fn(state, entry) {
        let #(offset, central) = state
        use #(crc, size) <- result.try(measure(entry))
        let header = local_header(entry.name, crc, size)
        use _ <- result.try(
          stream.write(writer, header) |> result.map_error(WriteFailed),
        )
        use _ <- result.try(copy(writer, entry))
        let next = offset + bit_array.byte_size(header) + size
        case next > limit {
          True -> Error(TooLarge)
          False ->
            Ok(
              #(next, [central_header(entry.name, crc, size, offset), ..central]),
            )
        }
      }),
    )
    let #(offset, headers) = central
    let directory = bit_array.concat(list.reverse(headers))
    let size = bit_array.byte_size(directory)
    let count = list.length(entries)
    use _ <- result.try(
      stream.write(writer, directory) |> result.map_error(WriteFailed),
    )
    use _ <- result.try(
      stream.write(writer, <<
        0x06054b50:32-little,
        0:16-little,
        0:16-little,
        count:16-little,
        count:16-little,
        size:32-little,
        offset:32-little,
        0:16-little,
      >>)
      |> result.map_error(WriteFailed),
    )
    stream.sync(writer) |> result.map_error(WriteFailed)
  }
  stream.close(writer)
  written
}

fn valid_name(entry: Entry) -> Result(Nil, Error) {
  let ascii =
    string.to_graphemes(entry.name)
    |> list.all(string.contains(name_characters, _))
  case ascii && entry.name != "" && !string_has_dots(entry.name) {
    True -> Ok(Nil)
    False -> Error(InvalidName(entry.name))
  }
}

const name_characters =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_."

fn string_has_dots(name: String) -> Bool {
  case name {
    "." | ".." -> True
    _ -> False
  }
}

/// The entry's CRC-32 and size, read in chunks.
fn measure(entry: Entry) -> Result(#(Int, Int), Error) {
  case
    stream.chunks(entry.source, 0, #(0, 0), fn(state, bytes) {
      let size = state.1 + bit_array.byte_size(bytes)
      case size > limit {
        True -> Error(TooLarge)
        False -> Ok(#(crc32(state.0, bytes), size))
      }
    })
  {
    Error(Nil) -> Error(Unreadable(entry.name))
    Ok(outcome) -> outcome
  }
}

fn copy(writer: stream.Writer, entry: Entry) -> Result(Nil, Error) {
  case
    stream.chunks(entry.source, 0, Nil, fn(_, bytes) {
      stream.write(writer, bytes) |> result.map_error(WriteFailed)
    })
  {
    Error(Nil) -> Error(Unreadable(entry.name))
    Ok(outcome) -> outcome
  }
}

// 1980-01-01 00:00:00 in MS-DOS time and date.
const dos_time = 0

const dos_date = 0x21

fn local_header(name: String, crc: Int, size: Int) -> BitArray {
  let name = <<name:utf8>>
  <<
    0x04034b50:32-little,
    20:16-little,
    0:16-little,
    0:16-little,
    dos_time:16-little,
    dos_date:16-little,
    crc:32-little,
    size:32-little,
    size:32-little,
    { bit_array.byte_size(name) }:16-little,
    0:16-little,
    name:bits,
  >>
}

fn central_header(name: String, crc: Int, size: Int, offset: Int) -> BitArray {
  let name = <<name:utf8>>
  <<
    0x02014b50:32-little,
    // Made by a Unix host, so the external attributes carry a file mode.
    0x031e:16-little,
    20:16-little,
    0:16-little,
    0:16-little,
    dos_time:16-little,
    dos_date:16-little,
    crc:32-little,
    size:32-little,
    size:32-little,
    { bit_array.byte_size(name) }:16-little,
    0:16-little,
    0:16-little,
    0:16-little,
    0:16-little,
    { 0o100600 * 65_536 }:32-little,
    offset:32-little,
    name:bits,
  >>
}

@external(erlang, "erlang", "crc32")
fn crc32(previous: Int, bytes: BitArray) -> Int
