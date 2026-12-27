//// HTTP/1.1 response body framing for the streaming transport and its
//// connection pool: how a response's headers delimit its body, and the body
//// bytes in a buffer under that framing.
////
//// Constructors compile to the atoms and tuples the pool and transport keep
//// in their state, such as `done`, `{length, N}`, and `{chunked, size}`.

import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/list
import gleam/string

/// What a client buffers before a response body at most: the head and the
/// trailers.
pub const max_head = 65_536

// The most a chunk-size line may hold.
const max_chunk_line = 1024

pub type Framing {
  /// The body has ended.
  Done
  /// The body ends when the server closes the connection.
  Close
  /// This many body bytes remain.
  Length(Int)
  Chunked(Chunk)
}

/// Chunked transfer coding: `Size` reads a chunk-size line, `Data` has N
/// bytes of chunk data left, `Crlf` ends a chunk, and `Trailers` skips
/// trailer lines.
pub type Chunk {
  Size
  Data(Int)
  Crlf
  Trailers
}

/// How a response with `status` and lowercase-named `headers` delimits its
/// body.
pub fn of(status: Int, headers: List(#(String, String))) -> Framing {
  use <- bool.guard(when: status == 204 || status == 304, return: Done)
  use <- bool.guard(
    when: has(headers, "transfer-encoding", "chunked"),
    return: Chunked(Size),
  )
  case list.key_find(headers, "content-length") {
    Ok(value) -> content_length_framing(value)
    Error(Nil) -> Close
  }
}

fn content_length_framing(value: String) -> Framing {
  let #(size, rest) = to_integer(trim(value))
  case decode.run(size, decode.int), rest == dynamic.string("") {
    Ok(0), True -> Done
    Ok(size), True if size > 0 -> Length(size)
    _, _ -> Close
  }
}

/// Whether the server asked to close the connection after this response.
pub fn closing(headers: List(#(String, String))) -> Bool {
  list.any(headers, fn(header) {
    header.0 == "connection"
    && list.any(string.split(header.1, ","), fn(token) {
      string.lowercase(string.trim(token)) == "close"
    })
  })
}

// Whether any header named `name` contains `token`, case-insensitively.
fn has(headers: List(#(String, String)), name: String, token: String) -> Bool {
  let nomatch = atom.to_dynamic(atom.create("nomatch"))
  list.any(headers, fn(header) {
    header.0 == name && find(string.lowercase(header.1), token) != nomatch
  })
}

/// The body bytes in `buffer`, the framing after them, and the bytes left
/// over for the next read, or why the body is malformed. Bytes after a
/// `Length` body are dropped.
pub fn unframe(
  framing: Framing,
  buffer: BitArray,
) -> Result(#(List(BitArray), Framing, BitArray), String) {
  case framing {
    Done -> Ok(#([], Done, <<>>))
    Close -> Ok(#(non_empty(buffer), Close, <<>>))
    Length(size) ->
      case bit_array.byte_size(buffer) {
        have if have >= size -> Ok(#([binary_part(buffer, 0, size)], Done, <<>>))
        have -> Ok(#(non_empty(buffer), Length(size - have), <<>>))
      }
    Chunked(chunk) -> chunks(chunk, buffer, [])
  }
}

fn non_empty(buffer: BitArray) -> List(BitArray) {
  case buffer {
    <<>> -> []
    _ -> [buffer]
  }
}

fn chunks(
  chunk: Chunk,
  buffer: BitArray,
  data: List(BitArray),
) -> Result(#(List(BitArray), Framing, BitArray), String) {
  case chunk {
    Data(size) ->
      case buffer {
        <<piece:bytes-size(size), rest:bytes>> ->
          chunks(Crlf, rest, [piece, ..data])
        <<>> -> Ok(#(list.reverse(data), Chunked(Data(size)), <<>>))
        _ ->
          Ok(
            #(
              list.reverse([buffer, ..data]),
              Chunked(Data(size - bit_array.byte_size(buffer))),
              <<>>,
            ),
          )
      }
    Crlf ->
      case buffer {
        <<"\r\n":utf8, rest:bytes>> -> chunks(Size, rest, data)
        <<>> | <<"\r":utf8>> -> Ok(#(list.reverse(data), Chunked(Crlf), buffer))
        _ -> Error("malformed chunk")
      }
    Size | Trailers -> line(chunk, buffer, data)
  }
}

fn line(
  chunk: Chunk,
  buffer: BitArray,
  data: List(BitArray),
) -> Result(#(List(BitArray), Framing, BitArray), String) {
  // A one-byte pattern is a memchr; a two-byte one is compiled per call.
  let found = match(buffer, <<"\n":utf8>>)
  use <- bool.lazy_guard(
    when: found == atom.to_dynamic(atom.create("nomatch")),
    return: fn() { incomplete_line(chunk, buffer, data) },
  )
  let offset = element(1, found)
  use <- bool.guard(when: offset == 0, return: Error("malformed chunk line"))
  let text_size = offset - 1
  case buffer {
    <<text:bytes-size(text_size), "\r\n":utf8, rest:bytes>> ->
      parse_line(chunk, offset, text, rest, data)
    _ -> Error("malformed chunk line")
  }
}

fn incomplete_line(
  chunk: Chunk,
  buffer: BitArray,
  data: List(BitArray),
) -> Result(#(List(BitArray), Framing, BitArray), String) {
  case bit_array.byte_size(buffer) {
    size if size > max_chunk_line && chunk == Size ->
      Error("chunk size line too long")
    size if size > max_head -> Error("trailers too large")
    _ -> Ok(#(list.reverse(data), Chunked(chunk), buffer))
  }
}

fn parse_line(
  chunk: Chunk,
  offset: Int,
  text: BitArray,
  rest: BitArray,
  data: List(BitArray),
) -> Result(#(List(BitArray), Framing, BitArray), String) {
  case chunk {
    Trailers if offset == 1 -> Ok(#(list.reverse(data), Done, rest))
    Trailers -> chunks(Trailers, rest, data)
    _ ->
      case chunk_size(text, 0, 0) {
        Ok(0) -> chunks(Trailers, rest, data)
        Ok(size) -> chunks(Data(size), rest, data)
        Error(Nil) -> Error("malformed chunk size")
      }
  }
}

// The hex size before any chunk extension; `digits` counts the digits read.
fn chunk_size(text: BitArray, size: Int, digits: Int) -> Result(Int, Nil) {
  case text {
    <<>> if digits > 0 -> Ok(size)
    <<byte, rest:bytes>> -> chunk_size_byte(byte, rest, size, digits)
    _ -> Error(Nil)
  }
}

fn chunk_size_byte(
  byte: Int,
  rest: BitArray,
  size: Int,
  digits: Int,
) -> Result(Int, Nil) {
  case hex_digit(byte) {
    Ok(digit) -> chunk_size(rest, size * 16 + digit, digits + 1)
    Error(Nil) ->
      case digits > 0 && is_chunk_delimiter(byte) {
        True -> Ok(size)
        False -> Error(Nil)
      }
  }
}

fn hex_digit(byte: Int) -> Result(Int, Nil) {
  use <- bool.guard(when: byte >= 0x30 && byte <= 0x39, return: Ok(byte - 0x30))
  hex_letter(byte)
}

fn hex_letter(byte: Int) -> Result(Int, Nil) {
  case byte {
    byte if byte >= 0x61 && byte <= 0x66 -> Ok(byte - 0x61 + 10)
    byte if byte >= 0x41 && byte <= 0x46 -> Ok(byte - 0x41 + 10)
    _ -> Error(Nil)
  }
}

fn is_chunk_delimiter(byte: Int) -> Bool {
  case byte {
    0x3B | 0x20 | 0x09 -> True
    _ -> False
  }
}

@external(erlang, "binary", "match")
fn match(subject: BitArray, pattern: BitArray) -> Dynamic

@external(erlang, "binary", "part")
fn binary_part(subject: BitArray, start: Int, length: Int) -> BitArray

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> Int

// OTP string operations for transfer tokens and content lengths.

@external(erlang, "string", "find")
fn find(text: String, pattern: String) -> Dynamic

@external(erlang, "string", "trim")
fn trim(text: String) -> String

@external(erlang, "string", "to_integer")
fn to_integer(text: String) -> #(Dynamic, Dynamic)
