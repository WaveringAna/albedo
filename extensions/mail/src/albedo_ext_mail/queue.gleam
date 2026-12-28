//// The session's queue as a page: everything waiting in its inbox, in the
//// order the session will read it, with actions to drop an input, move it
//// to the front, or clear the queue. The session owns the queue; this only
//// reads and edits it through its command bridge.

import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/letter
import albedo_sdk/mail
import albedo_sdk/queue
import albedo_wire/common
import albedo_wire/mail as wire
import albedo_wire_operations as ops
import albedo_wire_router as router
import gleam/bool
import gleam/http.{Delete}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

/// The most rows a page shows, the page schema's bound; the summary counts
/// the rest.
const shown = 200

/// `/queue`: the page.
pub fn operation() -> client_api.Operation {
  client_api.Operation(..client_api.operation(ops.op_read_queue), path: [
    #("session_id", common.BindingSession("/id")),
  ])
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let selected = case req.method, path {
    // The literal PUT path wins in OpenAPI, but DELETE can drop an item
    // whose id happens to be "order".
    Delete, ["sessions", id, "queue", "order"] ->
      Ok(router.DropQueued(id, "order"))
    _, _ -> api.route("mail", req.method, path)
  }
  use _ <- result.try(case selected {
    Ok(route) -> api.route_query(req, route)
    Error(_) -> api.parameters(req, [])
  })
  case selected {
    Ok(router.ReadQueue(id)) -> page(daemon, id)
    Ok(router.ClearQueue(id)) -> {
      use _ <- result.try(api.empty_body(req))
      use ids <- result.try(ids(daemon, id))
      use _ <- result.try(drop(daemon, id, ids))
      page(daemon, id)
    }
    Ok(router.DropQueued(id, item)) -> {
      use _ <- result.try(api.empty_body(req))
      use item <- result.try(segment(item))
      use dropped <- result.try(drop(daemon, id, [item]))
      case dropped {
        [] -> Error(not_queued())
        _ -> page(daemon, id)
      }
    }
    Ok(router.MoveQueuedFirst(id, item)) -> {
      use _ <- result.try(api.empty_body(req))
      use item <- result.try(segment(item))
      use _ <- result.try(arrange(daemon, id, [item]))
      page(daemon, id)
    }
    Ok(router.ArrangeQueue(id)) -> {
      use wire.QueueOrder(ids:) <- result.try(api.schema_body(
        req,
        wire.queue_order_decoder(),
      ))
      use <- bool.guard(
        list.any(ids, fn(id) { string.trim(id) == "" }),
        Error(api.invalid("queue item id is not valid")),
      )
      use <- bool.guard(
        list.length(ids) > mail.pending_limit,
        Error(api.invalid("too many ids")),
      )
      use _ <- result.try(arrange(daemon, id, ids))
      page(daemon, id)
    }
    _ ->
      case path {
        ["sessions", _, "queue", ..] ->
          Error(api.Failure(
            405,
            "method_not_allowed",
            "unsupported queue method",
          ))
        _ -> Error(api.Failure(404, "not_found", "queue resource not found"))
      }
  }
}

fn segment(value: String) -> Result(String, api.Failure) {
  uri.percent_decode(value)
  |> result.replace_error(api.invalid("queue item id is not valid"))
}

fn not_queued() -> api.Failure {
  api.Failure(
    404,
    "queue_item_not_found",
    "nothing with that id waits in the queue",
  )
}

fn failure(error: command.StateError) -> api.Failure {
  case error {
    command.SessionUnavailable ->
      api.Failure(404, "session_not_found", "session was not found")
    _ -> api.Failure(503, "queue_unavailable", command.state_error_text(error))
  }
}

fn unreadable() -> api.Failure {
  api.Failure(500, "queue_unreadable", "queue unreadable")
}

fn ids(
  daemon: extension.Daemon,
  session: String,
) -> Result(List(String), api.Failure) {
  case
    daemon.session_state(session).state(command.QueueRead(mail.pending_limit))
  {
    Ok(command.Queued(items, _)) ->
      Ok(list.map(items, fn(item: queue.Item) { item.id }))
    Ok(_) -> Error(unreadable())
    Error(error) -> Error(failure(error))
  }
}

fn drop(
  daemon: extension.Daemon,
  session: String,
  ids: List(String),
) -> Result(List(String), api.Failure) {
  case daemon.session_state(session).state(command.QueueDrop(ids)) {
    Ok(command.QueueDropped(dropped)) -> Ok(dropped)
    Ok(_) -> Error(unreadable())
    Error(error) -> Error(failure(error))
  }
}

fn arrange(
  daemon: extension.Daemon,
  session: String,
  ids: List(String),
) -> Result(Nil, api.Failure) {
  daemon.session_state(session).state(command.QueueArrange(ids))
  |> result.replace(Nil)
  |> result.map_error(failure)
}

fn page(
  daemon: extension.Daemon,
  session: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use actions <- result.try(
    actions(session)
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  case daemon.session_state(session).state(command.QueueRead(shown)) {
    Ok(command.Queued(items, total)) ->
      Ok(api.reply(
        200,
        wire.encode_queue_collection(wire.QueueCollection(
          items: list.map(items, queue.wire_item),
          total:,
          limit: mail.pending_limit,
          page: descriptor(actions, items, total),
        )),
      ))
    Ok(_) -> Error(unreadable())
    Error(error) -> Error(failure(error))
  }
}

fn descriptor(
  actions: client_api.Actions,
  items: List(queue.Item),
  total: Int,
) -> common.PageDescriptor {
  client_api.page(
    title: "queue",
    summary: case total {
      1 -> "1 input waiting"
      count -> int.to_string(count) <> " inputs waiting"
    }
      <> case total > shown {
      True -> ", the first " <> int.to_string(shown) <> " shown"
      False -> ""
    },
    empty_state: "nothing is waiting",
    glance: None,
    actions: actions,
    rows: list.map(items, fn(item) {
      common.PageRow(
        id: item.id,
        text: item.from <> " · " <> first_line(item.text),
        badge: Some(delivery_label(item.delivery)),
        tone: case item.last_error {
          Some(_) -> common.PageRowToneWarning
          None ->
            case item.delivery {
              letter.NextTurn -> common.PageRowToneMuted
              _ -> common.PageRowTonePlain
            }
        },
        detail: Some(detail(item)),
        resource: json.null(),
      )
    }),
  )
}

fn first_line(text: String) -> String {
  case string.split_once(text, "\n") {
    Ok(#(line, _)) -> line <> " …"
    Error(_) -> text
  }
}

fn delivery_label(delivery: letter.Delivery) -> String {
  case delivery {
    letter.Steer -> "next step"
    letter.AfterTurn -> "after the turn"
    letter.Alone -> "its own turn"
    _ -> "with the next turn"
  }
}

fn detail(item: queue.Item) -> String {
  let carried = case item.images, item.files {
    [], [] -> ""
    images, files ->
      "\n"
      <> string.join(
        list.flatten([
          case images {
            [] -> []
            _ -> [int.to_string(list.length(images)) <> " image(s)"]
          },
          list.map(files, fn(file) { file.name }),
        ]),
        ", ",
      )
  }
  let failed = case item.last_error {
    Some(error) -> "\nlast hand-off failed: " <> error
    None -> ""
  }
  wire.queue_item_kind_to_string(item.kind)
  <> " from "
  <> item.from
  <> "\n\n"
  <> item.text
  <> carried
  <> failed
}

fn actions(session: String) -> Result(client_api.Actions, String) {
  let session = #("session_id", common.BindingLiteral(json.string(session)))
  let item = #("item_id", common.BindingRow("/id"))
  client_api.actions([
    client_api.Action(
      id: "drop",
      label: "drop",
      keyboard_hint: "ctrl+x",
      confirmation: Some("Drop this queued item?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_drop_queued),
        path: [session, item],
      ),
    ),
    client_api.Action(
      id: "first",
      label: "move to the front",
      keyboard_hint: "ctrl+t",
      confirmation: None,
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_move_queued_first),
        path: [session, item],
      ),
    ),
    client_api.Action(
      id: "clear",
      label: "clear the queue",
      keyboard_hint: "",
      confirmation: Some("Clear the waiting queue?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_clear_queue),
        path: [session],
      ),
    ),
  ])
}
