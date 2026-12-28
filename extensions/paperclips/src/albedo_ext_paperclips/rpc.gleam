//// The vent operations the Python tool calls: filing, listing, and closing a
//// vent the model fixed. The user's triage runs through the /paperclips
//// command against the same global ledger.

import albedo_ext_paperclips/ledger as paperclips
import albedo_ext_paperclips/service
import albedo_sdk/rpc
import albedo_wire/paperclips as wire
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{Some}
import gleam/result

pub fn handle(
  store: paperclips.Store,
  cwd: String,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  handle_with(store, cwd, session, fn(_, _, _) { Nil }, method, args)
}

pub fn handle_with(
  store: paperclips.Store,
  cwd: String,
  session: String,
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  dispatch(store, cwd, session, invalidate, method, args)
  |> result.map_error(describe)
}

fn describe(error: paperclips.Error) -> #(String, String) {
  case error {
    paperclips.Invalid(message) -> #("invalid", message)
    paperclips.Conflict -> #("conflict", "vent changed")
    paperclips.NotFound -> #("not_found", "vent not found")
    paperclips.Storage(message) -> #("storage", message)
  }
}

fn parse(
  args: dynamic.Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, paperclips.Error) {
  rpc.args(args, allowed, decoder, paperclips.Invalid("invalid vent arguments"))
}

fn dispatch(
  store: paperclips.Store,
  cwd: String,
  session: String,
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, paperclips.Error) {
  case method {
    "paperclips.vent" -> {
      let decoder = {
        use topic <- decode.field("topic", decode.string)
        use message <- decode.field("message", decode.string)
        use title <- decode.optional_field("title", "", decode.string)
        use suggestion <- decode.optional_field("suggestion", "", decode.string)
        decode.success(#(topic, message, title, suggestion))
      }
      use #(topic, message, title, suggestion) <- result.try(parse(
        args,
        ["topic", "message", "title", "suggestion"],
        decoder,
      ))
      use topic <- result.try(
        wire.paperclip_topic_from_string(topic)
        |> result.replace_error(paperclips.Invalid(
          "unknown vent topic "
          <> topic
          <> "; use harness, workflow, bug, user, or other",
        )),
      )
      use vent <- result.try(paperclips.create(
        store,
        cwd,
        topic,
        title,
        message,
        suggestion,
        Some(session),
      ))
      invalidate(service.item_urls(vent.id), [], True)
      Ok(paperclips.to_json(vent))
    }
    "paperclips.resolve" -> {
      let decoder = {
        use id <- decode.field("id", decode.int)
        use note <- decode.field("note", decode.string)
        decode.success(#(id, note))
      }
      use #(id, note) <- result.try(parse(args, ["id", "note"], decoder))
      use vent <- result.try(paperclips.resolve(store, id, note, session))
      invalidate(service.item_urls(vent.id), [], True)
      Ok(paperclips.to_json(vent))
    }
    "paperclips.list" -> {
      let decoder = {
        use limit <- decode.optional_field("limit", 20, decode.int)
        decode.success(limit)
      }
      use limit <- result.try(parse(args, ["limit"], decoder))
      paperclips.list(store, limit)
      |> result.map(json.array(_, paperclips.to_json))
    }
    _ -> Error(paperclips.Invalid("unknown host operation"))
  }
}
