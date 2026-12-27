//// The artifacts HTTP service: the gallery for clients, and the frame routes
//// `albedo web` forwards pages through (extensions/artifacts/README.md).

import albedo_bytes/scalars
import albedo_bytes/term
import albedo_clock
import albedo_ext_artifacts/frame
import albedo_ext_artifacts/generated/sql/ledger_sql
import albedo_ext_artifacts/ledger
import albedo_ext_artifacts/waiting
import albedo_process/memo
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/priv
import albedo_wire/artifacts as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/http.{Get, Head}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

/// The page bridge (priv/artifacts/bridge.js), read once per daemon.
fn bridge() -> Result(String, String) {
  let cache = memo.new("albedo_ext_artifacts/bridge", decode.string)
  case memo.get(cache, "bridge") {
    Ok(source) -> Ok(source)
    Error(Nil) -> {
      use bytes <- result.try(priv.read(["artifacts", "bridge.js"]))
      use source <- result.try(
        bit_array.to_string(bytes)
        |> result.replace_error("priv/artifacts/bridge.js is not UTF-8"),
      )
      memo.put_for(cache, "bridge", source, for: daemon_lifetime_ms)
      Ok(source)
    }
  }
}

/// Longer than any daemon runs, so the bridge read stays for its lifetime.
const daemon_lifetime_ms = 3_153_600_000_000

fn selected(
  method: http.Method,
  path: List(String),
) -> Result(router.Route, router.Failure) {
  // A frame serves HEAD with the same headers as GET. A nested file occupies
  // one OpenAPI parameter. Try the exact control URLs before joining its tail.
  let method = case method, path {
    Head, ["frame", ..] -> Get
    _, _ -> method
  }
  case api.route("artifacts", method, path), path {
    Error(router.NotFound), ["frame", frame, version, ..rest] ->
      api.route("artifacts", method, [
        "frame",
        frame,
        version,
        string.join(rest, "/"),
      ])
    result, _ -> result
  }
}

pub fn admission(
  path: List(String),
  method: http.Method,
) -> extension.Admission {
  let limit = case selected(method, path) {
    Ok(router.SaveArtifactState(..)) -> ledger.state_limit + 4096
    Ok(router.ReportArtifactError(..)) -> 16_384
    _ -> 65_536
  }
  extension.Admission(extension.DaemonToken, limit)
}

pub fn handle(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  _live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  dispatch(daemon, path, req)
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = case selected(req.method, path) {
    Error(router.NotFound) -> Error(api.not_found())
    Error(router.MethodNotAllowed(methods)) -> {
      let methods = case path, methods {
        ["frame", ..], ["GET"] -> ["GET", "HEAD"]
        _, _ -> methods
      }
      Ok(api.allow(methods, "method is not allowed for this resource"))
    }
    Ok(route) -> {
      use _ <- result.try(case route {
        router.ListArtifacts
        | router.GetArtifact(_)
        | router.DeleteArtifact(_) -> api.accepts_json(req)
        _ -> Ok(Nil)
      })
      use query <- result.try(case route {
        router.GetArtifactFile(..) -> Ok([])
        _ -> api.route_query(req, route)
      })
      use _ <- result.try(case route {
        router.SaveArtifactState(..) | router.ReportArtifactError(..) -> Ok(Nil)
        _ -> api.empty_body(req)
      })
      case route {
        router.ListArtifacts -> gallery(daemon, query)
        router.GetArtifact(id) -> handle_get_item(daemon, id)
        router.DeleteArtifact(id) -> handle_delete_item(daemon, id)
        router.SaveArtifactState(key, version) ->
          handle_save_state(daemon, req, key, version)
        router.ReportArtifactError(key, version) ->
          handle_report_error(daemon, req, key, version)
        router.GetArtifactLatestVersion(key, version) ->
          handle_frame_version(daemon, key, version, query)
        router.GetArtifactFileByName(key, version) ->
          handle_frame_file(daemon, req, key, version, query)
        router.GetArtifactFile(key, version, tail) ->
          handle_frame_asset(daemon, req, key, version, tail)
        _ -> Error(api.not_found())
      }
    }
  }
  case outcome {
    Ok(reply) -> reply
    Error(failure) -> api.fail(failure)
  }
}

fn failure(error: ledger.Error) -> api.Failure {
  case error {
    ledger.Invalid(detail) -> api.invalid(detail)
    ledger.NotFound -> not_found()
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

fn not_found() -> api.Failure {
  api.Failure(404, "not_found", "no such artifact")
}

pub fn item_urls(id: String) -> List(String) {
  [router.path(router.GetArtifact(id)), router.path(router.ListArtifacts)]
}

fn emit_invalidation(
  daemon: extension.Daemon,
  id: String,
  session: String,
) -> Nil {
  daemon.invalidate(item_urls(id), [session], True)
}

fn handle_get_item(
  daemon: extension.Daemon,
  raw_id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(identifier(raw_id))
  use artifact <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  use history <- result.try(
    ledger.history(daemon.storage, id) |> result.map_error(failure),
  )
  use labels <- result.try(
    ledger.sessions(daemon.storage, [artifact.session])
    |> result.map_error(failure),
  )
  let item = summary(artifact, labels)
  Ok(api.reply(
    200,
    wire.encode_artifact_detail(wire.ArtifactDetail(
      id: item.id,
      key: item.key,
      title: item.title,
      version: item.version,
      versions: item.versions,
      entry: item.entry,
      session_id: item.session_id,
      session_name: item.session_name,
      session_deleted: item.session_deleted,
      workspace: item.workspace,
      created_at: item.created_at,
      updated_at: item.updated_at,
      bytes: item.bytes,
      history: list.map(history, wire_version),
      extra_properties: item.extra_properties,
    )),
  ))
}

fn handle_delete_item(
  daemon: extension.Daemon,
  raw_id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(identifier(raw_id))
  use artifact <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  use _ <- result.try(
    ledger.delete(daemon.storage, id) |> result.map_error(failure),
  )
  waiting.changed(id)
  emit_invalidation(daemon, id, artifact.session)
  Ok(api.no_content())
}

fn handle_save_state(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  capability: String,
  version: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(artifact, _) <- result.try(framed(daemon, capability, version))
  use _ <- result.try(require_text_or_json_content_type(req))
  use raw <- result.try(api.strict_json_bytes(req.body))
  use state <- result.try(
    decode.run(raw, wire.artifact_state_decoder())
    |> result.replace_error(api.invalid("state is a JSON object of strings")),
  )
  use _ <- result.try(
    ledger.set_state(daemon.storage, artifact.id, state)
    |> result.map_error(failure),
  )
  emit_invalidation(daemon, artifact.id, artifact.session)
  Ok(api.no_content())
}

fn handle_report_error(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  capability: String,
  version: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(artifact, found) <- result.try(framed(daemon, capability, version))
  use _ <- result.try(require_text_or_json_content_type(req))
  use raw <- result.try(api.strict_json_bytes(req.body))
  use reported <- result.try(reported_error(raw))
  use _ <- result.try(
    ledger.record_failure(
      daemon.storage,
      artifact.id,
      ledger_sql.FailuresRow(
        version: found.version,
        at: albedo_clock.system_ms(),
        message: reported.message,
        source: option.unwrap(reported.source, ""),
        line: option.unwrap(reported.line, 0),
        column: option.unwrap(reported.column, 0),
        stack: option.unwrap(reported.stack, ""),
      ),
    )
    |> result.map_error(failure),
  )
  emit_invalidation(daemon, artifact.id, artifact.session)
  Ok(api.no_content())
}

fn handle_frame_version(
  daemon: extension.Daemon,
  capability: String,
  version: String,
  query: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(artifact, _) <- result.try(framed(daemon, capability, version))
  use query <- result.try(api.decode_query_fields(
    query,
    params.decode_get_artifact_latest_version_query,
  ))
  let after = option.unwrap(query.after, 0)
  use <- bool.guard(
    after > 1_000_000_000,
    Error(api.invalid("query integer is outside its allowed range")),
  )
  use newest <- result.try(newer(daemon, artifact.id, artifact.version, after))
  Ok(
    api.reply(
      200,
      wire.encode_get_artifact_latest_version_response200(
        wire.GetArtifactLatestVersionResponse200(newest),
      ),
    )
    |> response.set_header(
      "cache-control",
      wire.get_artifact_latest_version_response200_headers_cache_control_to_string(
        wire.GetArtifactLatestVersionResponse200HeadersCacheControlNoStore,
      ),
    ),
  )
}

// A file whose name holds `#`, `?`, or `%`, which a paired browser cannot
// put in a path (extensions/artifacts/README.md): `.albedo/file?name=`, with the
// name taken exactly as given.
fn handle_frame_file(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  capability: String,
  version: String,
  query: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(artifact, found) <- result.try(framed(daemon, capability, version))
  // An invalid file path is hidden like a missing asset, including overlong names.
  use params.GetArtifactFileByNameQuery(name:, raw:) <- result.try(
    params.decode_get_artifact_file_by_name_query(query)
    |> result.map_error(fn(error) {
      case error {
        params.InvalidParameter("name", _) -> not_found()
        params.InvalidParameter("raw", _) ->
          api.invalid("raw must be true or false")
        _ -> api.invalid("a file selector takes one name")
      }
    }),
  )
  use <- bool.lazy_guard(!ledger.valid_path(name), fn() { Error(no_file(name)) })
  case raw {
    False -> file(daemon, req, artifact, found, version == "latest", name)
    True -> {
      use selected <- result.try(
        frame.resolve(found.files, name) |> result.replace_error(no_file(name)),
      )
      ledger.data(daemon.storage, selected.hash)
      |> result.map_error(failure)
      |> result.map(api.download)
    }
  }
}

fn handle_frame_asset(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  capability: String,
  version: String,
  raw_rest: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(artifact, found) <- result.try(framed(daemon, capability, version))
  let following = version == "latest"
  // A page asks for `my%20photo.png`; the manifest names `my photo.png`.
  let path = case raw_rest {
    "" -> ""
    _ ->
      string.split(raw_rest, "/")
      |> list.map(fn(segment) {
        uri.percent_decode(segment) |> result.unwrap(segment)
      })
      |> string.join("/")
  }
  // A page's relative paths resolve against the folder in its address:
  // a bare version would put them outside it, and an entry in a folder
  // needs that folder.
  use <- bool.lazy_guard(path == "" && !string.ends_with(req.path, "/"), fn() {
    Ok(redirect(version <> "/"))
  })
  use <- bool.lazy_guard(path == "" && string.contains(found.entry, "/"), fn() {
    Ok(redirect(frame.encoded_path(found.entry)))
  })
  let path = case path, string.ends_with(req.path, "/") {
    "", _ -> found.entry
    // Segments drop the trailing slash that asks for a folder's index.
    _, True -> path <> "/"
    _, False -> path
  }
  file(daemon, req, artifact, found, following, path)
}

fn no_file(path: String) -> api.Failure {
  api.Failure(
    404,
    "not_found",
    "this artifact has no " <> scalars.take(path, 200),
  )
}

/// The response for one file of a version: the page with its bridge, or the
/// file as stored.
fn file(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  artifact: ledger.Artifact,
  found: ledger.Version,
  following: Bool,
  path: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use file <- result.try(
    frame.resolve(found.files, path) |> result.replace_error(no_file(path)),
  )
  let etag = "\"" <> file.hash <> "\""
  case frame.is_html(file.path) {
    False -> {
      let cache = case following {
        // `latest/` names another version's file after the next update.
        True -> "no-cache"
        // A version's files never change, so they keep for good.
        False -> "private, max-age=31536000, immutable"
      }
      let fresh = request.get_header(req, "if-none-match") == Ok(etag)
      use <- bool.lazy_guard(fresh, fn() {
        Ok(
          response.new(304)
          |> response.set_header("cache-control", cache)
          |> response.set_header("etag", etag)
          |> response.set_body(mist.Bytes(bytes_tree.new())),
        )
      })
      use data <- result.try(
        ledger.data(daemon.storage, file.hash) |> result.map_error(failure),
      )
      Ok(
        response.new(200)
        |> response.set_header("content-type", frame.content_type(file.path))
        |> response.set_header("cache-control", cache)
        |> response.set_header("etag", etag)
        |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(data))),
      )
    }
    True -> {
      use data <- result.try(
        ledger.data(daemon.storage, file.hash) |> result.map_error(failure),
      )
      use source <- result.try(
        bridge() |> result.map_error(api.Failure(503, "bridge_missing", _)),
      )
      use state <- result.try(
        ledger.state(daemon.storage, artifact.id)
        |> result.map_error(failure),
      )
      let page =
        frame.inject(data, source, artifact, found.version, following, state)
      Ok(
        response.new(200)
        |> response.set_header("content-type", frame.content_type(file.path))
        // The page carries its saved storage, which changes.
        |> response.set_header("cache-control", "no-store")
        |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(page))),
      )
    }
  }
}

// Relative to the request, so it holds behind `albedo web`'s `/frame/` too.
fn redirect(location: String) -> response.Response(mist.ResponseData) {
  response.new(302)
  |> response.set_header("location", location)
  |> response.set_header("cache-control", "no-store")
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

// The latest version once it passes `after`: a tab open on `latest/` holds
// this open until the agent updates the page, or 25 s pass.
fn newer(
  daemon: extension.Daemon,
  id: String,
  latest: Int,
  after: Int,
) -> Result(Int, api.Failure) {
  use <- bool.guard(latest > after, Ok(latest))
  let read = fn() {
    ledger.latest(daemon.storage, id) |> result.map_error(failure)
  }
  let listening = waiting.listen(id)
  case read() {
    Ok(latest) if latest <= after -> {
      waiting.wait(listening, 25_000)
      read()
    }
    settled -> {
      waiting.close(listening)
      settled
    }
  }
}

/// A page's bridge posts a string, which a browser labels `text/plain`. A
/// paired frame loaded before its transport labelled what it forwards sends
/// no type at all, so a missing type reads as text too.
fn require_text_or_json_content_type(
  req: request.Request(BitArray),
) -> Result(Nil, api.Failure) {
  case request.get_header(req, "content-type") {
    Ok(content_type) ->
      case
        string.split(content_type, ";")
        |> list.first
        |> result.map(fn(value) { string.lowercase(string.trim(value)) })
      {
        Ok("application/json") | Ok("text/plain") -> Ok(Nil)
        _ ->
          Error(api.Failure(
            415,
            "unsupported_media_type",
            "unsupported request media type",
          ))
      }
    Error(_) -> Ok(Nil)
  }
}

fn identifier(id: String) -> Result(String, api.Failure) {
  use <- bool.guard(when: ledger.valid_id(id), return: Ok(id))
  Error(not_found())
}

// `{id}.{key}` and a version number or `latest`; anything wrong is the same
// 404, so a frame path says nothing about artifacts it cannot open.
fn framed(
  daemon: extension.Daemon,
  capability: String,
  version: String,
) -> Result(#(ledger.Artifact, ledger.Version), api.Failure) {
  let number = case version {
    "latest" -> Ok(None)
    _ ->
      case int.parse(version) {
        Ok(n) if n > 0 && n <= 9_223_372_036_854_775_807 -> Ok(Some(n))
        _ -> Error(Nil)
      }
  }
  case string.split_once(capability, "."), number {
    Ok(#(id, key)), Ok(version) ->
      case ledger.valid_id(id) {
        True ->
          ledger.framed(daemon.storage, id, key, version)
          |> result.replace_error(not_found())
        False -> Error(not_found())
      }
    _, _ -> Error(not_found())
  }
}

fn reported_error(
  raw: dynamic.Dynamic,
) -> Result(wire.ArtifactError, api.Failure) {
  let invalid = api.invalid("request fields have invalid values")
  use message <- result.try(
    decode.run(raw, decode.at(["message"], decode.string))
    |> result.replace_error(invalid),
  )
  use <- bool.guard(string.trim(message) == "", Error(invalid))
  case decode.run(raw, wire.artifact_error_decoder()) {
    Ok(report) -> Ok(report)
    Error(_) -> {
      // Older frames can report long diagnostics and negative positions.
      // Normalize only those values, leaving all keys and types for the schema.
      use fields <- result.try(
        decode.run(raw, decode.dict(decode.string, decode.dynamic))
        |> result.replace_error(invalid),
      )
      dict.map_values(fields, bound_diagnostic)
      |> term.to_dynamic
      |> decode.run(wire.artifact_error_decoder())
      |> result.replace_error(invalid)
    }
  }
}

fn bound_diagnostic(key: String, value: dynamic.Dynamic) -> dynamic.Dynamic {
  case key {
    "message" | "source" | "stack" -> {
      let limit = case key {
        "message" -> 4000
        "source" -> 2000
        _ -> 8000
      }
      decode.run(value, decode.string)
      |> result.map(fn(text) { dynamic.string(scalars.take(text, limit)) })
      |> result.unwrap(value)
    }
    "line" | "column" ->
      decode.run(value, decode.int)
      |> result.map(fn(number) { dynamic.int(int.max(number, 0)) })
      |> result.unwrap(value)
    _ -> value
  }
}

fn gallery(
  daemon: extension.Daemon,
  query: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    api.Matched(query, None),
    params.decode_list_artifacts_query,
  ))
  use token <- result.try(api.page_continuation(
    daemon.home,
    "artifacts",
    query.next,
  ))
  use after <- result.try(case token {
    None -> Ok(None)
    Some(state) -> cursor(state) |> result.map(Some)
  })
  use items <- result.try(
    ledger.page(daemon.storage, after, query.limit, query.session)
    |> result.map_error(failure),
  )
  use labels <- result.try(
    ledger.sessions(
      daemon.storage,
      items |> list.map(fn(item) { item.session }) |> list.unique,
    )
    |> result.map_error(failure),
  )
  let next =
    api.next_page_token(
      daemon.home,
      "artifacts",
      list.length(items) == query.limit,
      list.last(items)
        |> result.map(fn(item) {
          int.to_string(item.updated_at) <> ":" <> item.id
        }),
    )
  Ok(api.reply(
    200,
    wire.encode_artifact_page(wire.ArtifactPage(
      items: list.map(items, summary(_, labels)),
      next:,
    )),
  ))
}

fn cursor(state: String) -> Result(#(Int, String), api.Failure) {
  case string.split_once(state, ":") {
    Ok(#(at, id)) ->
      int.parse(at)
      |> result.map(fn(at) { #(at, id) })
      |> result.replace_error(api.page_failure(api.ContinuationInvalid))
    Error(_) -> Error(api.page_failure(api.ContinuationInvalid))
  }
}

fn summary(
  artifact: ledger.Artifact,
  labels: dict.Dict(String, Option(String)),
) -> wire.Artifact {
  let #(name, deleted) = case dict.get(labels, artifact.session) {
    Ok(label) -> #(label, False)
    Error(_) -> #(None, True)
  }
  wire.Artifact(
    id: artifact.id,
    key: artifact.key,
    title: artifact.title,
    version: artifact.version,
    versions: artifact.versions,
    entry: artifact.entry,
    session_id: artifact.session,
    session_name: name,
    session_deleted: deleted,
    workspace: artifact.workspace,
    created_at: artifact.created_at,
    updated_at: artifact.updated_at,
    bytes: artifact.bytes,
    extra_properties: dict.new(),
  )
}

fn wire_version(version: ledger.Version) -> wire.ArtifactVersion {
  wire.ArtifactVersion(
    version: version.version,
    entry: version.entry,
    created_at: version.created_at,
    cell_id: version.cell,
    files: list.map(version.files, fn(file) {
      wire.ArtifactFile(file.path, file.size)
    }),
    bytes: version.bytes,
  )
}
