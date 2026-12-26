//// Downloads one file by appending to a partial file, continuing from the
//// bytes that are already there. The caller checks the result.

import albedo_file
import albedo_file/info
import albedo_http
import gleam/bool
import gleam/bytes_tree.{type BytesTree}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri.{type Uri, Uri}

pub type Failure {
  Interrupted
  Refused(status: Int)
  /// The server sent more bytes than the file has.
  TooLong
  Unwritable
}

/// How long one read may wait.
const read_ms = 60_000

const redirect_limit = 5

/// Bytes held before they are appended to the file.
const buffer_limit = 1_048_576

/// Downloads `url` to `partial` until it holds `size` bytes, reporting the
/// bytes it holds. A transfer that breaks off is continued at once if it
/// brought anything.
pub fn resume(
  options: albedo_http.Options,
  origin: String,
  url: String,
  partial: String,
  size: Int,
  report: fn(Int) -> Nil,
) -> Result(Nil, Failure) {
  use from <- result.try(start(partial, size))
  report(from)
  use <- bool.guard(from == size, Ok(Nil))
  let sent = {
    use #(status, connection) <- result.try(open(
      options,
      origin,
      url,
      from,
      redirect_limit,
    ))
    use <- albedo_http.with_connection(connection)
    use from <- result.try(case status {
      206 -> Ok(from)
      // The server ignored the range and sends the whole file.
      200 -> clear(partial) |> result.replace(0)
      _ -> Error(Refused(status))
    })
    copy(connection, partial, from, size, bytes_tree.new(), report)
  }
  case sent, held(partial) {
    Error(Interrupted), held if held > from ->
      resume(options, origin, url, partial, size, report)
    Error(failure), _ -> Error(failure)
    Ok(Nil), _ -> Ok(Nil)
  }
}

/// The byte to continue from. A partial file that is too long starts again.
fn start(partial: String, size: Int) -> Result(Int, Failure) {
  case held(partial) {
    held if held > size -> clear(partial) |> result.replace(0)
    held -> Ok(held)
  }
}

fn held(partial: String) -> Int {
  info.read(partial)
  |> result.map(fn(found) { found.size })
  |> result.unwrap(0)
}

fn clear(partial: String) -> Result(Nil, Failure) {
  albedo_file.write(partial, <<>>) |> result.replace_error(Unwritable)
}

/// Requests `url` from byte `from`, following redirects, and returns the final
/// status with the connection at the start of its body.
fn open(
  options: albedo_http.Options,
  origin: String,
  url: String,
  from: Int,
  redirects: Int,
) -> Result(#(Int, albedo_http.Connection), Failure) {
  let headers = case from {
    0 -> []
    _ -> [#("range", "bytes=" <> int.to_string(from) <> "-")]
  }
  use connection <- result.try(
    albedo_http.open_method(
      options,
      "GET",
      url,
      headers,
      string_tree.new(),
      read_ms,
    )
    |> result.replace_error(Interrupted),
  )
  case albedo_http.receive_within(connection, read_ms) {
    Ok(albedo_http.Headers(status:, headers:, ..)) if status / 100 == 3 -> {
      albedo_http.close(connection)
      use next <- result.try(
        target(origin, url, headers) |> result.replace_error(Refused(status)),
      )
      use <- bool.guard(redirects == 0, Error(Refused(status)))
      open(options, origin, next, from, redirects - 1)
    }
    Ok(albedo_http.Headers(status:, ..)) -> Ok(#(status, connection))
    _ -> {
      albedo_http.close(connection)
      Error(Interrupted)
    }
  }
}

fn target(
  origin: String,
  url: String,
  headers: List(#(String, String)),
) -> Result(String, Nil) {
  use #(_, location) <- result.try(
    list.find(headers, fn(header) { string.lowercase(header.0) == "location" }),
  )
  use base <- result.try(uri.parse(url))
  use location <- result.try(uri.parse(location))
  use next <- result.try(uri.merge(base, location))
  use origin <- result.try(uri.parse(origin))
  case trusted(origin, next) {
    True -> Ok(uri.to_string(next))
    False -> Error(Nil)
  }
}

/// Whether a redirect may be followed: within `origin`, or to Hugging Face's
/// own hosts, which serve the files.
fn trusted(origin: Uri, next: Uri) -> Bool {
  let same =
    origin.scheme == next.scheme
    && origin.host == next.host
    && origin.port == next.port
  same
  || case next {
    Uri(scheme: Some("https"), host: Some(host), ..) -> {
      let host = "." <> string.lowercase(host)
      string.ends_with(host, ".huggingface.co")
      || string.ends_with(host, ".hf.co")
    }
    _ -> False
  }
}

fn copy(
  connection: albedo_http.Connection,
  partial: String,
  done: Int,
  size: Int,
  buffer: BytesTree,
  report: fn(Int) -> Nil,
) -> Result(Nil, Failure) {
  let flush = fn(buffer) {
    use _ <- result.map(
      albedo_file.append(partial, bytes_tree.to_bit_array(buffer))
      |> result.replace_error(Unwritable),
    )
    report(done + bytes_tree.byte_size(buffer))
  }
  case albedo_http.receive_within(connection, read_ms) {
    Ok(albedo_http.Data(bytes:, final:)) -> {
      let buffer = bytes_tree.append(buffer, bytes)
      let held = bytes_tree.byte_size(buffer)
      use <- bool.guard(done + held > size, Error(TooLong))
      use <- bool.lazy_guard(!final && held < buffer_limit, fn() {
        copy(connection, partial, done, size, buffer, report)
      })
      use _ <- result.try(flush(buffer))
      case final, done + held == size {
        True, True -> Ok(Nil)
        True, False -> Error(Interrupted)
        False, _ ->
          copy(connection, partial, done + held, size, bytes_tree.new(), report)
      }
    }
    Ok(albedo_http.Headers(..)) | Error(_) -> {
      use _ <- result.try(flush(buffer))
      Error(Interrupted)
    }
  }
}
