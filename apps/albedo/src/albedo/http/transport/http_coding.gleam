//// zstd content coding for daemon HTTP bodies, on OTP 29's `zstd`. A
//// response is compressed when its request's Accept-Encoding admits zstd; a
//// request body may arrive compressed once the client has seen the
//// `zstd_requests` capability. Proxy relay routes also take gzip bodies.

import albedo_web/accept
import gleam/bool
import gleam/bytes_tree.{type BytesTree}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/result
import gleam/string
import mist

/// Smaller bodies would not shrink by more than a frame header costs.
const minimum_bytes = 1024

/// Whether an Accept-Encoding header admits zstd, by name or wildcard, with
/// a quality above zero. A malformed header admits nothing.
fn accepts_zstd(header: String) -> Bool {
  use <- bool.guard(string.code_unit_size(header) > 8192, False)
  case accept.parse(header) {
    Error(Nil) -> False
    Ok(codings) -> accept.coding_quality(codings, "zstd") > 0
  }
}

@external(erlang, "albedo_http_api", "zstd_compress")
fn compress(data: BytesTree) -> BytesTree

pub type Coding {
  Zstd
  Gzip
}

pub type DecodeError {
  TooLarge
  Malformed
}

/// Decodes a request body within `limit` bytes. A zstd body must be one frame
/// that declares its decoded size and decodes to exactly that. A gzip body is
/// one or more whole members.
pub fn decode(
  data: BitArray,
  coding: Coding,
  limit: Int,
) -> Result(BitArray, DecodeError) {
  case coding {
    Zstd -> zstd_decompress(data, limit)
    Gzip -> gzip_decompress(data, limit)
  }
}

@external(erlang, "albedo_http_api", "zstd_decompress")
fn zstd_decompress(data: BitArray, limit: Int) -> Result(BitArray, DecodeError)

@external(erlang, "albedo_http_api", "gzip_decompress")
fn gzip_decompress(data: BitArray, limit: Int) -> Result(BitArray, DecodeError)

/// Whether the request's Accept-Encoding admits zstd.
fn accepts(req: Request(a)) -> Bool {
  request.get_header(req, "accept-encoding")
  |> result.map(accepts_zstd)
  |> result.unwrap(False)
}

/// Compresses a JSON or text body of at least `minimum_bytes` when the request
/// accepts zstd. Validators describe the decoded representation either way.
pub fn encode(
  req: Request(a),
  reply: Response(mist.ResponseData),
) -> Response(mist.ResponseData) {
  let textual =
    response.get_header(reply, "content-type")
    |> result.map(fn(kind) {
      string.starts_with(kind, "application/json")
      || string.starts_with(kind, "application/problem+json")
      || string.starts_with(kind, "text/")
    })
    |> result.unwrap(False)
  case reply.body, textual {
    mist.Bytes(body), True -> {
      let reply = vary(reply)
      case
        bytes_tree.byte_size(body) >= minimum_bytes
        && response.get_header(reply, "content-encoding") == Error(Nil)
        && accepts(req)
      {
        True ->
          reply
          |> response.set_header("content-encoding", "zstd")
          |> response.set_body(mist.Bytes(compress(body)))
        False -> reply
      }
    }
    _, _ -> reply
  }
}

fn vary(reply: Response(a)) -> Response(a) {
  let value = case response.get_header(reply, "vary") {
    Ok(existing) -> existing <> ", Accept-Encoding"
    Error(_) -> "Accept-Encoding"
  }
  response.set_header(reply, "vary", value)
}
