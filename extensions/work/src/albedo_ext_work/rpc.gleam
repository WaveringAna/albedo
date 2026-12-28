//// The same ledger operations used by the Python tool and other clients.

import albedo_ext_work/ledger as work
import albedo_ext_work/service
import albedo_sdk/rpc
import albedo_sdk/storage
import albedo_sdk/worktree.{type Origins}
import albedo_wire/work as wire
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result

pub fn handle(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  handle_with(store, origins, cwd, fn(_, _, _) { Nil }, method, args)
}

pub fn handle_with(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  dispatch(store, origins, cwd, invalidate, method, args)
  |> result.map_error(describe)
}

fn describe(error: work.Error) -> #(String, String) {
  case error {
    work.Invalid(message) -> #("invalid", message)
    work.NotFound -> #("not_found", "work item not found")
    work.Conflict -> #(
      "conflict",
      "work item changed; read it again before editing",
    )
    work.Storage(message) -> #("storage", message)
  }
}

fn parse(
  args: dynamic.Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, work.Error) {
  rpc.args(args, allowed, decoder, work.Invalid("invalid work arguments"))
}

fn id_decoder() -> decode.Decoder(Int) {
  decode.field("id", decode.int, decode.success)
}

fn invalidate_item(
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  cwd: String,
  item: work.Item,
) -> Nil {
  let urls =
    list.unique([cwd, item.workspace])
    |> list.flat_map(service.item_urls(item.id, _))
  invalidate(urls, [], True)
}

fn dispatch(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, work.Error) {
  case method {
    "work.list" -> {
      let decoder = {
        use after <- decode.optional_field("after", 0, decode.int)
        use limit <- decode.optional_field("limit", 50, decode.int)
        decode.success(#(after, limit))
      }
      use #(after, limit) <- result.try(parse(args, ["after", "limit"], decoder))
      work.list(store, origins, cwd, after, limit)
      |> result.map(json.array(_, work.to_json))
    }
    "work.get" -> {
      use id <- result.try(parse(args, ["id"], id_decoder()))
      work.get(store, origins, cwd, id) |> result.map(work.to_json)
    }
    "work.create" -> {
      let decoder = {
        use title <- decode.field("title", decode.string)
        use notes <- decode.optional_field("notes", "", decode.string)
        use parent <- decode.optional_field(
          "parent",
          None,
          decode.optional(decode.int),
        )
        decode.success(#(title, notes, parent))
      }
      use #(title, notes, parent) <- result.try(parse(
        args,
        ["title", "notes", "parent"],
        decoder,
      ))
      use item <- result.try(work.create(
        store,
        origins,
        cwd,
        title,
        notes,
        parent,
      ))
      invalidate_item(invalidate, cwd, item)
      Ok(work.to_json(item))
    }
    "work.update" -> {
      use id <- result.try(
        decode.run(args, id_decoder())
        |> result.replace_error(work.Invalid("invalid work arguments")),
      )
      use current <- result.try(work.get(store, origins, cwd, id))
      let decoder = {
        use revision <- decode.field("revision", decode.int)
        use title <- decode.optional_field(
          "title",
          current.title,
          decode.string,
        )
        use notes <- decode.optional_field(
          "notes",
          current.notes,
          decode.string,
        )
        use status <- decode.optional_field(
          "status",
          wire.work_item_status_to_string(current.status),
          decode.string,
        )
        use session <- decode.optional_field(
          "session",
          current.session,
          decode.optional(decode.string),
        )
        use run <- decode.optional_field(
          "run",
          current.run,
          decode.optional(decode.string),
        )
        decode.success(#(revision, title, notes, status, session, run))
      }
      use #(revision, title, notes, status, session, run) <- result.try(parse(
        args,
        ["id", "revision", "title", "notes", "status", "session", "run"],
        decoder,
      ))
      use status <- result.try(
        wire.work_item_status_from_string(status)
        |> result.replace_error(work.Invalid(
          "unknown work status "
          <> status
          <> "; use open, active, blocked, done, or cancelled",
        )),
      )
      use item <- result.try(work.update(
        store,
        origins,
        cwd,
        work.Item(
          ..current,
          revision: revision,
          title: title,
          notes: notes,
          status: status,
          session: session,
          run: run,
        ),
      ))
      invalidate_item(invalidate, cwd, item)
      Ok(work.to_json(item))
    }
    "work.delete" -> {
      use #(id, revision) <- result.try(
        parse(args, ["id", "revision"], {
          use id <- decode.field("id", decode.int)
          use revision <- decode.field("revision", decode.int)
          decode.success(#(id, revision))
        }),
      )
      use item <- result.try(work.delete(store, origins, cwd, id, revision))
      invalidate_item(invalidate, cwd, item)
      Ok(work.to_json(item))
    }
    _ -> Error(work.Invalid("unknown host operation"))
  }
}
