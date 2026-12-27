import albedo/agent/model_loop/loop
import albedo/observation/events as view
import albedo/records/storage/images
import albedo/records/turn
import albedo/runtime
import albedo/session/history/session_history
import albedo/session/history/session_provider
import albedo/session/session_state
import albedo_bytes/scalars
import albedo_model as types
import gleam/bool
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

const id_length = 8

pub fn shake(
  state: session_state.State(message),
  selectors: List(String),
) -> #(session_state.State(message), Result(json.Json, String)) {
  let ledger = runtime.ledger(state.host)
  case images.media(ledger, state.info.id) {
    Error(error) -> #(state, Error(error))
    Ok(media) ->
      case selectors {
        [] -> {
          let #(state, clips) = clips(state, media)
          #(state, Ok(listing(media, clips)))
        }
        _ ->
          case busy(state), chosen(media, selectors) {
            Some(why), _ -> #(state, Error(why))
            None, Error(why) -> #(state, Error(why))
            None, Ok([]) -> #(
              state,
              Error("nothing to shake: " <> summary(media)),
            )
            None, Ok(dropped) -> drop(state, media, dropped)
          }
      }
  }
}

/// the running request may still read these. wait until it is replaced or done
pub fn release(
  state: session_state.State(message),
) -> session_state.State(message) {
  case state.shaken {
    [] -> state
    held ->
      case images.release_unnamed(runtime.ledger(state.host), held) {
        Ok(_) -> session_state.State(..state, shaken: [])
        Error(error) ->
          session_state.emit(
            state,
            view.error("shake cleanup skipped: " <> error),
          )
      }
  }
}

/// A switch already supplies a fresh projection, including any shaken rows.
pub fn switched(
  state: session_state.State(message),
  selection: loop.Selection,
) -> #(session_state.State(message), Result(loop.Refresh, String)) {
  #(
    session_state.State(..state, history_rewritten: False),
    Ok(loop.Switched(selection)),
  )
}

pub fn reloaded(
  state: session_state.State(message),
) -> #(session_state.State(message), Result(loop.Refresh, String)) {
  use <- bool.guard(when: !state.history_rewritten, return: #(
    state,
    Ok(loop.Unchanged),
  ))
  let state = session_state.State(..state, history_rewritten: False)
  case session_history.ensure_history(state) {
    Error(error) -> #(state, Error(error))
    Ok(state) -> #(
      state,
      session_history.projected_entries(
        state.history,
        state.info.provider,
        state.info.protocol,
      )
        |> result.map(loop.Reloaded),
    )
  }
}

fn busy(state: session_state.State(message)) -> option.Option(String) {
  case turn.running(state.activity) {
    Some(turn.Run(work: turn.Turn(..), ..)) | None -> None
    Some(_) ->
      Some(
        "the session is compacting or summarizing its history; shake it once that finishes",
      )
  }
}

fn chosen(
  media: List(images.Media),
  selectors: List(String),
) -> Result(List(String), String) {
  use picked <- result.map(
    list.try_map(selectors, fn(selector) {
      case string.lowercase(selector) {
        "all" -> Ok(list.map(media, fn(item) { item.hash }))
        "audio" as kind | "video" as kind | "image" as kind ->
          Ok(
            media
            |> list.filter(fn(item) { kind_name(item.mime_type) == kind })
            |> list.map(fn(item) { item.hash }),
          )
        prefix -> matching(media, prefix)
      }
    }),
  )
  let picked = list.flatten(picked)
  media
  |> list.map(fn(item) { item.hash })
  |> list.filter(list.contains(picked, _))
}

fn matching(
  media: List(images.Media),
  prefix: String,
) -> Result(List(String), String) {
  let ids = ids(media)
  case list.filter(media, fn(item) { string.starts_with(item.hash, prefix) }) {
    [item] -> Ok([item.hash])
    [] ->
      Error(
        "no media matches "
        <> prefix
        <> "; select audio, video, image, all, or one of "
        <> id_list(media, ids),
      )
    several ->
      Error(prefix <> " matches more than one: " <> id_list(several, ids))
  }
}

fn drop(
  state: session_state.State(message),
  media: List(images.Media),
  dropped: List(String),
) -> #(session_state.State(message), Result(json.Json, String)) {
  let ledger = runtime.ledger(state.host)
  let running = turn.running(state.activity) != None
  let shaken = {
    use #(rows, held) <- result.try(images.shake(
      ledger,
      state.info.id,
      dropped,
      running,
    ))
    use left <- result.map(images.media(ledger, state.info.id))
    #(rows, held, left)
  }
  case shaken {
    Error(error) -> #(state, Error(error))
    Ok(#(rows, held_back, left)) -> {
      let state =
        session_state.media_removed(state, running, held_back)
        |> session_state.invalidate(
          view.StaleSession,
          "/sessions/" <> state.info.id,
        )
        |> session_state.invalidate(
          view.StaleContext,
          "/sessions/" <> state.info.id <> "/context",
        )
      let #(state, clips) = clips(state, left)
      let ids = ids(media)
      let gone =
        list.filter(media, fn(item) { list.contains(dropped, item.hash) })
      let message =
        "Removed "
        <> summary(gone)
        <> " from "
        <> int.to_string(rows)
        <> " row(s), each now marked with what it lost. Earlier messages changed, so the next request misses the provider's prompt cache once."
      #(
        state,
        Ok(
          answer(left, clips, message, [
            #("shaken", json.array(gone, fn(item) { entry(item, ids) })),
            #("rows", json.int(rows)),
          ]),
        ),
      )
    }
  }
}

fn listing(media: List(images.Media), clips: Clips) -> json.Json {
  let ids = ids(media)
  let lines =
    list.map(media, fn(item) {
      "\n  "
      <> scalars.take(item.hash, ids)
      <> "  "
      <> item.mime_type
      <> "  "
      <> size_text(item.bytes)
      <> "  "
      <> string.join(
        list.map(item.places, fn(place: images.Place) {
          case place.call {
            Some(_) -> "tool result, row "
            None -> "message, row "
          }
          <> int.to_string(place.seq)
        }),
        "; ",
      )
    })
  let held_text = case clips.held {
    Some(held) ->
      "; its clips take "
      <> size_text(held)
      <> " of the "
      <> size_text(clips.budget)
      <> " of clips a request carries"
    None -> ""
  }
  answer(
    media,
    clips,
    case media {
      [] -> "This session's history holds no stored pictures or clips."
      _ ->
        summary(media)
        <> held_text
        <> ":"
        <> string.concat(lines)
        <> "\nShake audio, video, image, all, or ids to drop them from the history for good."
    },
    [],
  )
}

fn size_text(bytes: Int) -> String {
  case bytes {
    _ if bytes < 1024 -> int.to_string(bytes) <> " B"
    _ if bytes < 1_048_576 -> int.to_string(bytes / 1024) <> " KiB"
    _ -> types.mebibytes(bytes)
  }
}

fn answer(
  media: List(images.Media),
  clips: Clips,
  message: String,
  extra: List(#(String, json.Json)),
) -> json.Json {
  let ids = ids(media)
  json.object([
    #("media", json.array(media, fn(item) { entry(item, ids) })),
    #("clips_held", json.nullable(clips.held, json.int)),
    #("clip_budget", json.int(clips.budget)),
    #("message", json.string(message)),
    ..extra
  ])
}

fn entry(item: images.Media, ids: Int) -> json.Json {
  json.object([
    #("id", json.string(scalars.take(item.hash, ids))),
    #("kind", json.string(kind_name(item.mime_type))),
    #("mime_type", json.string(item.mime_type)),
    #("bytes", json.int(item.bytes)),
    #(
      "places",
      json.array(item.places, fn(place: images.Place) {
        json.object([
          #("row", json.int(place.seq)),
          #(
            "from",
            json.string(case place.call {
              Some(_) -> "tool_result"
              None -> "message"
            }),
          ),
          #("call_id", json.nullable(place.call, json.string)),
        ])
      }),
    ),
  ])
}

/// what the session's next request carries of clips, and the budget its
/// model's wire allows, albedo's own without a provider.
type Clips {
  Clips(held: option.Option(Int), budget: Int)
}

fn clips(
  state: session_state.State(message),
  media: List(images.Media),
) -> #(session_state.State(message), Clips) {
  case session_provider.configured_client(state) {
    Error(_) -> #(state, Clips(None, types.request_clip_budget))
    Ok(#(state, client)) -> {
      let budget = client.images.clip_budget
      // loading the history takes seconds in a long session
      let clips_listed =
        list.any(media, fn(item) { kind_name(item.mime_type) != "image" })
      case clips_listed {
        False -> #(state, Clips(Some(0), budget))
        True ->
          case session_history.ensure_history(state) {
            Error(_) -> #(state, Clips(None, budget))
            Ok(state) -> #(
              state,
              Clips(
                Some(budget - session_history.clip_room(state, client.images)),
                budget,
              ),
            )
          }
      }
    }
  }
}

fn ids(media: List(images.Media)) -> Int {
  let hashes = list.map(media, fn(item) { item.hash })
  unique_length(hashes, id_length)
}

fn unique_length(hashes: List(String), length: Int) -> Int {
  let prefixes = list.map(hashes, scalars.take(_, length))
  case
    length >= 64 || list.length(list.unique(prefixes)) == list.length(hashes)
  {
    True -> length
    False -> unique_length(hashes, length + 1)
  }
}

fn id_list(media: List(images.Media), ids: Int) -> String {
  media
  |> list.map(fn(item) {
    scalars.take(item.hash, ids) <> " (" <> item.mime_type <> ")"
  })
  |> string.join(", ")
}

fn kind_name(mime_type: String) -> String {
  case mime_type {
    "audio/" <> _ -> "audio"
    "video/" <> _ -> "video"
    _ -> "image"
  }
}

fn summary(media: List(images.Media)) -> String {
  let count = fn(kind, word) {
    case list.count(media, fn(item) { kind_name(item.mime_type) == kind }) {
      0 -> []
      n -> [int.to_string(n) <> " " <> word]
    }
  }
  case
    list.flatten([
      count("audio", "audio clip(s)"),
      count("video", "video clip(s)"),
      count("image", "picture(s)"),
    ])
  {
    [] -> "no media"
    parts -> string.join(parts, ", ")
  }
}
