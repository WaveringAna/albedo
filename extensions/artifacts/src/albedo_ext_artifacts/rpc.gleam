//// The host calls behind the Python `artifacts` module: uploading files by
//// hash, saving versions, and reading back what the agent and the page made.

import albedo_ext_artifacts/frame
import albedo_ext_artifacts/generated/sql/ledger_sql
import albedo_ext_artifacts/ledger
import albedo_ext_artifacts/service
import albedo_ext_artifacts/waiting
import albedo_sdk/host
import albedo_sdk/rpc
import albedo_sdk/storage
import albedo_sdk/web_gateway
import gleam/bit_array
import gleam/bool
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn handle(
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "artifacts.web_origin" -> {
      use _ <- result.try(
        rpc.fields(args, [], #("invalid", "expected no arguments")),
      )
      web_gateway.origin()
      |> result.map(json.string)
      |> result.replace_error(#("unavailable", "albedo web is not running"))
    }
    _ ->
      dispatch(context, method, args)
      |> result.map_error(describe)
  }
}

fn describe(error: ledger.Error) -> #(String, String) {
  case error {
    ledger.Invalid(message) -> #("invalid", message)
    ledger.NotFound -> #("not_found", "no such artifact")
    ledger.Storage(message) -> #("storage", message)
  }
}

fn parse(
  args: dynamic.Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, ledger.Error) {
  rpc.args(args, allowed, decoder, ledger.Invalid("invalid artifact arguments"))
}

fn id_field(next: fn(String) -> decode.Decoder(a)) -> decode.Decoder(a) {
  use id <- decode.field("id", decode.string)
  next(id)
}

fn known(id: String) -> Result(String, ledger.Error) {
  use <- bool.guard(when: ledger.valid_id(id), return: Ok(id))
  Error(ledger.NotFound)
}

fn dispatch(
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, ledger.Error) {
  let store = context.storage
  let session = context.session
  case method {
    "artifacts.missing" -> rpc_missing(args, store)
    "artifacts.upload" -> rpc_upload(args, store)
    "artifacts.save" -> rpc_save(context, args)
    "artifacts.list" -> rpc_list(session, args, store)
    "artifacts.get" -> rpc_get(args, store)
    "artifacts.read" -> rpc_read(args, store)
    "artifacts.state" -> rpc_state(args, store)
    "artifacts.errors" -> rpc_errors(args, store)
    // The latest version's files with their hashes, which `update` merges
    // the changed files into.
    "artifacts.manifest" -> rpc_manifest(args, store)
    "artifacts.frame" -> rpc_frame(args, store)
    _ -> Error(ledger.Invalid("unknown host operation"))
  }
}

fn rpc_missing(
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use hashes <- result.try(parse(
    args,
    ["hashes"],
    decode.field("hashes", decode.list(decode.string), decode.success),
  ))
  ledger.missing(store, hashes) |> result.map(json.array(_, json.string))
}

fn rpc_upload(
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use #(hash, data) <- result.try(
    parse(args, ["hash", "data"], {
      use hash <- decode.field("hash", decode.string)
      use data <- decode.field("data", decode.string)
      decode.success(#(hash, data))
    }),
  )
  use bytes <- result.try(
    bit_array.base64_decode(data)
    |> result.replace_error(ledger.Invalid("file data is not base64")),
  )
  ledger.put(store, hash, bytes) |> result.replace(json.null())
}

fn rpc_save(
  context: host.Context,
  args: dynamic.Dynamic,
) -> Result(json.Json, ledger.Error) {
  let store = context.storage
  let session = context.session
  let workspace = context.workspace
  use save <- result.try(
    parse(args, ["id", "title", "entry", "files", "cell"], {
      use id <- decode.optional_field(
        "id",
        None,
        decode.optional(decode.string),
      )
      use title <- decode.optional_field(
        "title",
        None,
        decode.optional(decode.string),
      )
      use entry <- decode.optional_field(
        "entry",
        None,
        decode.optional(decode.string),
      )
      use files <- decode.optional_field(
        "files",
        None,
        decode.optional(
          decode.list({
            use path <- decode.field("path", decode.string)
            use hash <- decode.field("hash", decode.string)
            use size <- decode.field("size", decode.int)
            decode.success(ledger.File(path:, hash:, size:))
          }),
        ),
      )
      use cell <- decode.optional_field(
        "cell",
        None,
        decode.optional(decode.string),
      )
      decode.success(ledger.Save(
        id:,
        title:,
        entry:,
        files:,
        session:,
        workspace:,
        cell:,
      ))
    }),
  )
  use _ <- result.try(case save.id {
    Some(id) -> known(id) |> result.replace(Nil)
    None -> Ok(Nil)
  })
  use #(artifact, created) <- result.try(ledger.save(store, save))
  waiting.changed(artifact.id)
  context.invalidate(service.item_urls(artifact.id), [artifact.session], True)
  Ok(
    json.object([
      #("artifact", summary(artifact)),
      #("created", json.bool(created)),
    ]),
  )
}

fn rpc_list(
  session: String,
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use #(limit, current) <- result.try(
    parse(args, ["limit", "current"], {
      use limit <- decode.optional_field("limit", 20, decode.int)
      use current <- decode.optional_field("current", False, decode.bool)
      decode.success(#(limit, current))
    }),
  )
  use <- guard_limit(limit)
  ledger.page(store, None, limit, case current {
    True -> Some(session)
    False -> None
  })
  |> result.map(json.array(_, summary))
}

fn rpc_get(
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use #(id, version) <- result.try(parse(args, ["id", "version"], versioned()))
  use id <- result.try(known(id))
  use artifact <- result.try(ledger.get(store, id))
  use found <- result.try(ledger.version(store, id, version))
  Ok(described(artifact, found))
}

fn rpc_read(
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use #(#(id, version), path) <- result.try(
    parse(args, ["id", "version", "path"], {
      use pair <- decode.then(versioned())
      use path <- decode.optional_field(
        "path",
        None,
        decode.optional(decode.string),
      )
      decode.success(#(pair, path))
    }),
  )
  use id <- result.try(known(id))
  use found <- result.try(ledger.version(store, id, version))
  let path = option.unwrap(path, found.entry)
  use file <- result.try(
    list.find(found.files, fn(file) { file.path == path })
    |> result.replace_error(ledger.Invalid(
      path <> " is not a file of version " <> int_text(found.version),
    )),
  )
  use bytes <- result.try(ledger.data(store, file.hash))
  Ok(
    json.object([
      #("data", json.string(bit_array.base64_encode(bytes, True))),
    ]),
  )
}

fn rpc_state(
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use id <- result.try(parse(args, ["id"], id_field(decode.success)))
  use id <- result.try(known(id))
  use _ <- result.try(ledger.get(store, id))
  use text <- result.try(ledger.state(store, id))
  // Stored as the JSON the page sent, which the module decodes.
  Ok(json.object([#("state", json.string(text))]))
}

fn rpc_errors(
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use id <- result.try(parse(args, ["id"], id_field(decode.success)))
  use id <- result.try(known(id))
  use _ <- result.try(ledger.get(store, id))
  ledger.failures(store, id)
  |> result.map(
    json.array(_, fn(failure) {
      json.object([
        #("version", json.int(failure.version)),
        #("at", json.int(failure.at)),
        #("message", json.string(failure.message)),
        #("source", json.string(failure.source)),
        #("line", json.int(failure.line)),
        #("column", json.int(failure.column)),
        #("stack", json.string(failure.stack)),
      ])
    }),
  )
}

fn rpc_manifest(
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use id <- result.try(parse(args, ["id"], id_field(decode.success)))
  use id <- result.try(known(id))
  use found <- result.try(ledger.version(store, id, None))
  Ok(
    json.object([
      #("entry", json.string(found.entry)),
      #(
        "files",
        json.array(found.files, fn(file) {
          json.object([
            #("path", json.string(file.path)),
            #("hash", json.string(file.hash)),
            #("size", json.int(file.size)),
          ])
        }),
      ),
    ]),
  )
}

fn rpc_frame(
  args: dynamic.Dynamic,
  store: storage.Storage,
) -> Result(json.Json, ledger.Error) {
  use #(id, version) <- result.try(parse(args, ["id", "version"], versioned()))
  use id <- result.try(known(id))
  use artifact <- result.try(ledger.get(store, id))
  use found <- result.try(ledger.version(store, id, version))
  let path = frame.address(artifact, option.map(version, fn(_) { found }))
  Ok(json.object([#("path", json.string(path))]))
}

fn guard_limit(
  limit: Int,
  next: fn() -> Result(json.Json, ledger.Error),
) -> Result(json.Json, ledger.Error) {
  use <- bool.guard(
    when: limit < 1 || limit > 200,
    return: Error(ledger.Invalid("1 <= limit <= 200 required")),
  )
  next()
}

fn versioned() -> decode.Decoder(#(String, Option(Int))) {
  use id <- decode.field("id", decode.string)
  use version <- decode.optional_field(
    "version",
    None,
    decode.optional(decode.int),
  )
  decode.success(#(id, version))
}

fn int_text(value: Int) -> String {
  json.to_string(json.int(value))
}

/// An artifact as the model sees it.
fn summary(artifact: ledger.Artifact) -> json.Json {
  json.object(fields(artifact))
}

fn fields(artifact: ledger.Artifact) -> List(#(String, json.Json)) {
  [
    #("id", json.string(artifact.id)),
    #("title", json.string(artifact.title)),
    #("version", json.int(artifact.version)),
    #("versions", json.int(artifact.versions)),
    #("entry", json.string(artifact.entry)),
    #("session", json.string(artifact.session)),
    #("workspace", json.string(artifact.workspace)),
    #("created_at", json.int(artifact.created_at)),
    #("updated_at", json.int(artifact.updated_at)),
    #("bytes", json.int(artifact.bytes)),
  ]
}

/// An artifact at one version, with that version's files and their sizes.
fn described(artifact: ledger.Artifact, found: ledger.Version) -> json.Json {
  let artifact =
    ledger_sql.ArtifactRow(
      ..artifact,
      version: found.version,
      entry: found.entry,
      bytes: found.bytes,
    )
  json.object(
    list.append(fields(artifact), [
      #(
        "files",
        json.object(
          list.map(found.files, fn(file) { #(file.path, json.int(file.size)) }),
        ),
      ),
    ]),
  )
}
