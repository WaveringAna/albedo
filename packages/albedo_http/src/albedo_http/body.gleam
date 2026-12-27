//// A request body as `albedo_http` writes it: iodata, as a
//// `StringTree`, that may carry parts besides bytes.
////
//// - A deferred part has a known size and is read only while the body is
////   written, so a body of many large parts holds one payload at a time.
//// - A digest part stands for bytes computed over the whole body. Its
////   placeholder takes its place while the digest reads the body, and its
////   digest's bytes replace the placeholder on the wire.
////
//// `deferred` and `digest` return a part as a `StringTree` to place in the
//// body at any depth, inside encoded JSON for instance. `zstd` and `gzip`
//// wrap a whole body for compression. The rules are this module's: a body
//// carries at most one digest part, no deferred part follows it, and the
//// digest's bytes are exactly as long as its placeholder. A body that holds
//// a deferred part is never compressed, since compressing it would hold
//// every payload in memory at once.
////
//// `albedo_http_ffi.erl` tells each untyped iodata term apart; this
//// module walks the body into a typed plan and owns what a plan means: its
//// length on the wire, how it is written, and the bytes it stands for.

import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string_tree.{type StringTree}

/// A part as it sits in a body's iodata. The constructors compile to the
/// tagged tuples `albedo_http_ffi:piece/1` recognises.
type Part {
  AlbedoHttpDeferred(size: Int, read: fn() -> Result(BitArray, Nil))
  AlbedoHttpDigest(
    init: fn() -> Dynamic,
    update: fn(Dynamic, BitArray) -> Dynamic,
    emit: fn(Dynamic) -> BitArray,
    placeholder: BitArray,
  )
}

/// `{albedo_http_compress, Encoding, Body}`, a body sent compressed.
type Compressed {
  AlbedoHttpCompress(encoding: Encoding, body: StringTree)
}

type Encoding {
  Zstd
  Gzip
}

/// A part of `size` bytes that `read` returns while the body is written. A
/// read that fails or returns another size fails the request.
pub fn deferred(size: Int, read: fn() -> Result(BitArray, Nil)) -> StringTree {
  coerce(AlbedoHttpDeferred(size, read))
}

/// A digest part. `init`, `update` and `emit` compute the digest of the whole
/// body, fed in order with `placeholder` where the part stands; `emit`'s
/// bytes then go on the wire in its place and must be exactly as long.
pub fn digest(
  init init: fn() -> state,
  update update: fn(state, BitArray) -> state,
  emit emit: fn(state) -> BitArray,
  placeholder placeholder: BitArray,
) -> StringTree {
  coerce(AlbedoHttpDigest(
    init: coerce(init),
    update: coerce(update),
    emit: coerce(emit),
    placeholder:,
  ))
}

/// `body` sent zstd-compressed under `content-encoding: zstd`, for a server
/// known to accept that. A body with a deferred part is sent as it is.
pub fn zstd(body: StringTree) -> StringTree {
  coerce(AlbedoHttpCompress(Zstd, body))
}

/// `body` sent gzip-compressed under `content-encoding: gzip`, as `zstd`.
pub fn gzip(body: StringTree) -> StringTree {
  coerce(AlbedoHttpCompress(Gzip, body))
}

/// Why a body cannot be sent.
pub type Invalid {
  /// The body is not iodata of bytes and parts.
  Malformed
  /// A second digest part.
  SecondDigest
  /// A deferred part after the digest part.
  DeferredAfterDigest
  /// A deferred part's read failed or returned another size.
  UnreadablePart
  /// The digest's bytes are not as long as its placeholder.
  DigestLength
}

/// The words for `invalid`.
pub fn describe(invalid: Invalid) -> String {
  case invalid {
    Malformed -> "a request body is not iodata"
    SecondDigest -> "a request body may carry at most one digest part"
    DeferredAfterDigest -> "a deferred body part cannot follow a digest part"
    UnreadablePart -> "a deferred body part is missing or damaged"
    DigestLength -> "a body digest is not as long as its placeholder"
  }
}

/// The body to send and its content encoding: a body `zstd` or `gzip`
/// wrapped compressed once, so a resend sends the same bytes. A body with a
/// deferred part, or one that cannot be materialized, goes out as it is, and
/// sending it reports any error.
pub fn encode(body: StringTree) -> #(Option(String), StringTree) {
  let value: Dynamic = coerce(body)
  case
    is_tuple(value)
    && tuple_size(value) == 3
    && element(1, value) == atom.to_dynamic(atom.create("albedo_http_compress"))
  {
    False -> #(None, body)
    True -> {
      let AlbedoHttpCompress(encoding, inner) = coerce(value)
      let plain = case compressible(inner) {
        True -> materialize(inner)
        False -> Error(Malformed)
      }
      case plain, encoding {
        Ok(plain), Zstd -> #(
          Some("zstd"),
          coerce(iolist_to_binary(zstd_compress(plain))),
        )
        Ok(plain), Gzip -> #(Some("gzip"), coerce(gzip_compress(plain)))
        Error(_), _ -> #(None, inner)
      }
    }
  }
}

/// What the walk found in a body.
type Plan {
  /// No parts: the body is written as it is.
  Plain
  /// Data runs and parts in order, the body's length on the wire, and its
  /// digest, if any.
  Segmented(segments: List(Segment), length: Int, digest: Option(Part))
}

type Segment {
  /// In-memory iodata.
  Data(bytes: Dynamic)
  /// A deferred part, read when it is written.
  Deferred(size: Int, read: fn() -> Result(BitArray, Nil))
  /// Where the digest's bytes go, `placeholder`'s size.
  Digest(emit: fn(Dynamic) -> BitArray, placeholder: BitArray)
}

/// The digest's state while a body is written: no digest, fed every byte so
/// far, or emitted.
type Hasher {
  Unhashed
  Hashing(update: fn(Dynamic, BitArray) -> Dynamic, state: Dynamic)
  Done
}

/// A body ready to write.
pub opaque type Prepared {
  EmptyBody
  PlainBody(body: StringTree)
  SegmentedBody(segments: List(Segment), hasher: Hasher)
}

/// Why a body could not be written.
pub type WriteFailure {
  /// `send` refused bytes, for this reason.
  SendError(reason: Dynamic)
  /// The body broke a rule while it was written.
  WriteInvalid(Invalid)
}

/// The body's length on the wire and the form `write` sends, or the rule it
/// breaks.
pub fn prepare(body: StringTree) -> Result(#(Int, Prepared), Invalid) {
  case segments(body) {
    Ok(Plain) ->
      case string_tree.byte_size(body) {
        0 -> Ok(#(0, EmptyBody))
        length -> Ok(#(length, PlainBody(body)))
      }
    Ok(Segmented(segments, length, digest)) ->
      Ok(#(length, SegmentedBody(segments, hasher(digest))))
    Error(invalid) -> Error(invalid)
  }
}

/// Whether a body may be compressed: it is valid and holds no deferred part.
fn compressible(body: StringTree) -> Bool {
  case segments(body) {
    Ok(Plain) -> True
    Ok(Segmented(segments, ..)) ->
      !list.any(segments, fn(segment) {
        case segment {
          Deferred(..) -> True
          _ -> False
        }
      })
    Error(_) -> False
  }
}

/// Writes the body through `send`. Each send returns once the socket has
/// taken its segment, so at most one deferred payload is held at a time.
pub fn write(
  body: Prepared,
  send: fn(StringTree) -> Result(Nil, Dynamic),
) -> Result(Nil, WriteFailure) {
  let send = fn(data: Dynamic) {
    case send(coerce(data)) {
      Ok(Nil) -> Ok(Nil)
      Error(reason) -> Error(SendError(reason))
    }
  }
  case body {
    EmptyBody -> Ok(Nil)
    PlainBody(body) -> send(coerce(body))
    SegmentedBody(segments, hasher) -> write_segments(send, segments, hasher)
  }
}

fn write_segments(
  send: fn(Dynamic) -> Result(Nil, WriteFailure),
  segments: List(Segment),
  hasher: Hasher,
) -> Result(Nil, WriteFailure) {
  case segments {
    [] -> Ok(Nil)
    [Data(data), ..rest] ->
      case send(data) {
        Ok(Nil) -> write_segments(send, rest, feed(hasher, data))
        Error(failure) -> Error(failure)
      }
    [Deferred(size, read), ..rest] ->
      case read_payload(size, read) {
        Error(invalid) -> Error(WriteInvalid(invalid))
        Ok(payload) ->
          case send(coerce(payload)) {
            Ok(Nil) -> write_segments(send, rest, feed(hasher, coerce(payload)))
            Error(failure) -> Error(failure)
          }
      }
    [Digest(emit, placeholder), ..rest] ->
      case digest_value(emit, placeholder, rest, hasher) {
        Error(invalid) -> Error(WriteInvalid(invalid))
        Ok(value) ->
          case send(coerce(value)) {
            Ok(Nil) -> write_segments(send, rest, Done)
            Error(failure) -> Error(failure)
          }
      }
  }
}

/// The exact bytes sent on the wire, with deferred parts read and the digest
/// in place, or the rule the body breaks.
pub fn materialize(body: StringTree) -> Result(BitArray, Invalid) {
  let materialized =
    albedo_protect.rescue(fn() {
      case segments(body) {
        Ok(Plain) -> Ok(iolist_to_binary(coerce(body)))
        Ok(Segmented(segments, _, digest)) -> fold(segments, hasher(digest), [])
        Error(invalid) -> Error(invalid)
      }
    })
  case materialized {
    Ok(result) -> result
    Error(_) -> Error(Malformed)
  }
}

fn fold(
  segments: List(Segment),
  hasher: Hasher,
  out: List(Dynamic),
) -> Result(BitArray, Invalid) {
  case segments {
    [] -> Ok(iolist_to_binary(coerce(list.reverse(out))))
    [Data(data), ..rest] -> fold(rest, feed(hasher, data), [data, ..out])
    [Deferred(size, read), ..rest] ->
      case read_payload(size, read) {
        Ok(payload) ->
          fold(rest, feed(hasher, coerce(payload)), [coerce(payload), ..out])
        Error(invalid) -> Error(invalid)
      }
    [Digest(emit, placeholder), ..rest] ->
      case digest_value(emit, placeholder, rest, hasher) {
        Ok(value) -> fold(rest, Done, [coerce(value), ..out])
        Error(invalid) -> Error(invalid)
      }
  }
}

/// A plain body as one binary: a resend keeps it off the heap, not as the
/// encoder's many small pieces. A body with parts stays as it is.
pub fn compact(body: StringTree) -> StringTree {
  case albedo_protect.rescue(fn() { iolist_to_binary(coerce(body)) }) {
    Ok(bytes) -> coerce(bytes)
    Error(crash) ->
      case crash.reason == atom.to_dynamic(atom.create("badarg")) {
        True -> body
        False -> albedo_protect.raise(crash)
      }
  }
}

fn hasher(digest: Option(Part)) -> Hasher {
  case digest {
    Some(AlbedoHttpDigest(init:, update:, ..)) -> Hashing(update, init())
    _ -> Unhashed
  }
}

fn feed(hasher: Hasher, data: Dynamic) -> Hasher {
  case hasher {
    Hashing(update, state) ->
      Hashing(update, update(state, iolist_to_binary(data)))
    _ -> hasher
  }
}

/// The digest's bytes. The walk guarantees that only in-memory data segments
/// follow the digest part, so the digest covers them before they are written.
fn digest_value(
  emit: fn(Dynamic) -> BitArray,
  placeholder: BitArray,
  rest: List(Segment),
  hasher: Hasher,
) -> Result(BitArray, Invalid) {
  case hasher {
    Hashing(update, state) -> {
      let tail =
        list.filter_map(rest, fn(segment) {
          case segment {
            Data(data) -> Ok(data)
            _ -> Error(Nil)
          }
        })
      let value =
        emit(update(update(state, placeholder), iolist_to_binary(coerce(tail))))
      case bit_array.byte_size(value) == bit_array.byte_size(placeholder) {
        True -> Ok(value)
        False -> Error(DigestLength)
      }
    }
    Unhashed | Done -> Error(Malformed)
  }
}

fn read_payload(
  size: Int,
  read: fn() -> Result(BitArray, Nil),
) -> Result(BitArray, Invalid) {
  case read() {
    Ok(payload) ->
      case bit_array.byte_size(payload) == size {
        True -> Ok(payload)
        False -> Error(UnreadablePart)
      }
    Error(Nil) -> Error(UnreadablePart)
  }
}

/// One term of a body's iodata, as `albedo_http_ffi:piece/1` tells
/// it apart.
type Piece {
  /// A binary or a byte, kept as the term it was, and its size.
  Bytes(term: Dynamic, size: Int)
  /// A list cell; its tail may be a binary, as iodata allows.
  Cons(head: Dynamic, tail: Dynamic)
  Empty
  PartPiece(part: Part)
}

/// The walk so far: the current data run (reversed), the finished segments
/// (reversed), the length on the wire, whether a deferred part was seen,
/// and the digest part.
type Walk {
  Walk(
    current: List(Dynamic),
    done: List(Segment),
    length: Int,
    deferred: Bool,
    digest: Option(Part),
  )
}

fn segments(body: StringTree) -> Result(Plan, Invalid) {
  case walk(coerce(body), Walk([], [], 0, False, None)) {
    Error(invalid) -> Error(invalid)
    Ok(Walk(deferred: False, digest: None, ..)) -> Ok(Plain)
    Ok(Walk(current:, done:, length:, digest:, ..)) ->
      Ok(Segmented(list.reverse(flush(current, done)), length, digest))
  }
}

fn walk(term: Dynamic, state: Walk) -> Result(Walk, Invalid) {
  case piece(term) {
    Bytes(term, size) ->
      Ok(
        Walk(
          ..state,
          current: [term, ..state.current],
          length: state.length + size,
        ),
      )
    Empty -> Ok(state)
    Cons(head, tail) ->
      case walk(head, state) {
        Ok(state) -> walk(tail, state)
        Error(invalid) -> Error(invalid)
      }
    PartPiece(AlbedoHttpDeferred(size, read)) ->
      case state.digest {
        Some(_) -> Error(DeferredAfterDigest)
        None ->
          Ok(
            Walk(
              ..state,
              current: [],
              done: [Deferred(size, read), ..flush(state.current, state.done)],
              length: state.length + size,
              deferred: True,
            ),
          )
      }
    PartPiece(AlbedoHttpDigest(emit:, placeholder:, ..) as digest) ->
      case state.digest {
        Some(_) -> Error(SecondDigest)
        None ->
          Ok(
            Walk(
              ..state,
              current: [],
              done: [
                Digest(emit, placeholder),
                ..flush(state.current, state.done)
              ],
              length: state.length + bit_array.byte_size(placeholder),
              digest: Some(digest),
            ),
          )
      }
  }
}

fn flush(current: List(Dynamic), done: List(Segment)) -> List(Segment) {
  case current {
    [] -> done
    _ -> [Data(coerce(list.reverse(current))), ..done]
  }
}

@external(erlang, "albedo_http_ffi", "piece")
fn piece(term: Dynamic) -> Piece

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> BitArray

@external(erlang, "zstd", "compress")
fn zstd_compress(plain: BitArray) -> Dynamic

@external(erlang, "zlib", "gzip")
fn gzip_compress(plain: BitArray) -> BitArray

@external(erlang, "erlang", "is_tuple")
fn is_tuple(value: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_size")
fn tuple_size(value: Dynamic) -> Int

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
