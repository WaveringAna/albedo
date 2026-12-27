//// Bounded transcript pages and content reads over durable session history.

import albedo_sdk/storage
import albedo_sdk/transcript

import albedo/http/http_api
import albedo/observation/events as session_events
import albedo/platform/refusal.{type Refusal}
import albedo/records/attachments/uploads
import albedo/records/history/projection as history_projection
import albedo/records/history/source_pages
import albedo/records/storage/images as stored_images
import albedo/records/storage/operations
import albedo/records/storage/sessions/session_lookup
import albedo_bytes/scalars
import albedo_model as types
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/images
import albedo_sdk/message_content as events
import albedo_sdk/renderer
import albedo_sdk/store
import albedo_web/byte_range
import albedo_web/etag
import albedo_wire/sessions as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import mist

pub type Cursor {
  Cursor(
    upper: Int,
    continuation_upper: Int,
    direction: String,
    position: Int,
    continuation_after: Int,
    entry_offset: Int,
    only_continuations: Bool,
    rows: Int,
    /// On a backwards page, how many of the newest entries this read finds a
    /// newer page already showed: a row with more entries than a page holds
    /// is shown over several pages, newest entries first.
    hidden: Int,
  )
}

fn history_cursor_decoder() -> decode.Decoder(Cursor) {
  use upper <- decode.field("upper", decode.int)
  use continuation_upper <- decode.field("continuation_upper", decode.int)
  use direction <- decode.field("direction", decode.string)
  use position <- decode.field("position", decode.int)
  use continuation_after <- decode.field("continuation_after", decode.int)
  use entry_offset <- decode.field("entry_offset", decode.int)
  use only_continuations <- decode.field("only_continuations", decode.bool)
  use rows <- decode.field("rows", decode.int)
  use hidden <- decode.optional_field("hidden", 0, decode.int)
  decode.success(Cursor(
    upper,
    continuation_upper,
    direction,
    position,
    continuation_after,
    entry_offset,
    only_continuations,
    rows,
    hidden,
  ))
}

fn history_binding(id: String, view: String, limit: Int) -> String {
  router.path(router.GetHistory(id))
  <> "?"
  <> view
  <> ":"
  <> int.to_string(limit)
}

fn token(
  secret: String,
  id: String,
  view: String,
  limit: Int,
  cursor: Cursor,
) -> Option(String) {
  let value =
    json.object([
      #("upper", json.int(cursor.upper)),
      #("continuation_upper", json.int(cursor.continuation_upper)),
      #("direction", json.string(cursor.direction)),
      #("position", json.int(cursor.position)),
      #("continuation_after", json.int(cursor.continuation_after)),
      #("entry_offset", json.int(cursor.entry_offset)),
      #("only_continuations", json.bool(cursor.only_continuations)),
      #("rows", json.int(cursor.rows)),
      #("hidden", json.int(cursor.hidden)),
    ])
    |> json.to_string
  Some(sdk_http_api.page_token(secret, history_binding(id, view, limit), value))
}

pub fn project(
  secret: String,
  ledger: store.Store,
  id: String,
  view: String,
  limit: Int,
  cursor: Cursor,
) -> Result(json.Json, sdk_http_api.Failure) {
  use page <- result.try(project_page(secret, ledger, id, view, limit, cursor))
  use read <- result.try(case view {
    "checkpoints" -> {
      let items =
        list.filter_map(page.items, fn(entry) {
          history_projection.checkpoint(entry) |> option.to_result(Nil)
        })
      Ok(
        wire.HistoryReadCheckpointPage(wire.CheckpointPage(
          items:,
          older: page.older,
          newer: page.newer,
          high_water: page.high_water,
          turn_outcomes: None,
        )),
      )
    }
    _ -> entries(ledger, id, page) |> result.map(wire.HistoryReadHistoryPage)
  })
  Ok(wire.encode_history_read(read))
}

type ProjectedPage {
  ProjectedPage(
    items: List(history_projection.Entry),
    older: Option(String),
    newer: Option(String),
    high_water: Int,
  )
}

fn project_page(
  secret: String,
  ledger: store.Store,
  id: String,
  view: String,
  limit: Int,
  cursor: Cursor,
) -> Result(ProjectedPage, sdk_http_api.Failure) {
  let direction = case cursor.direction {
    "before" -> source_pages.Before(cursor.position)
    _ -> source_pages.After(cursor.position)
  }
  use source <- result.try(
    source_pages.read_range(
      ledger,
      source_pages.Range(
        transcript.Snapshot(id, cursor.upper, cursor.continuation_upper),
        direction,
        cursor.rows,
        cursor.continuation_after,
      ),
    )
    |> result.map_error(refusal.unavailable),
  )
  let projected = projected_entries(source, cursor, view)
  let #(skipped, shown) = case cursor.direction, cursor.entry_offset {
    "before", 0 ->
      newest(
        list.take(projected, list.length(projected) - cursor.hidden),
        limit,
      )
    _, offset -> #(offset, list.drop(projected, offset) |> list.take(limit))
  }
  // A backwards page that starts inside a row continues with that row's
  // earlier entries: the older page reads the row again and leaves out the
  // entries from here on, which this page and newer ones show.
  let #(first_position, hidden) =
    older_position(cursor, shown, projected, skipped, source)

  let older = case
    source.has_older || skipped > 0 && cursor.direction == "before"
  {
    True ->
      token(
        secret,
        id,
        view,
        limit,
        Cursor(
          cursor.upper,
          cursor.continuation_upper,
          "before",
          first_position,
          0,
          0,
          False,
          limit,
          hidden,
        ),
      )
    False -> None
  }
  let newer =
    newer_token(
      secret,
      id,
      view,
      limit,
      cursor,
      source,
      skipped + list.length(shown),
      list.length(projected),
    )
  Ok(ProjectedPage(items: shown, older:, newer:, high_water: cursor.upper))
}

fn entries(
  ledger: store.Store,
  id: String,
  page: ProjectedPage,
) -> Result(wire.HistoryPage, sdk_http_api.Failure) {
  let run_ids =
    list.filter_map(page.items, fn(entry) {
      option.to_result(entry.turn_id, Nil)
    })
    |> set.from_list
  use failed <- result.try(case set.is_empty(run_ids) {
    True -> Ok([])
    False ->
      operations.failed_turns(ledger, id)
      |> result.map_error(refusal.unavailable)
  })
  let outcomes =
    list.filter(failed, fn(pair) { set.contains(run_ids, pair.0) })
    |> list.map(fn(pair) {
      #(pair.0, session_events.reason(pair.1.0, pair.1.1))
    })
    |> dict.from_list
  let budget = 262_144 / int.max(1, list.length(page.items))
  use items <- result.try(
    list.try_map(page.items, history_projection.to_wire(id, _, budget))
    |> result.map_error(refusal.unavailable),
  )
  Ok(wire.HistoryPage(
    items:,
    older: page.older,
    newer: page.newer,
    high_water: page.high_water,
    turn_outcomes: Some(outcomes),
  ))
}

/// A session snapshot without entries still needs its backward cursor.
pub fn tail(
  secret: String,
  ledger: store.Store,
  id: String,
  upper: Int,
  continuation_upper: Int,
  limit: Int,
) -> Result(wire.HistoryPage, sdk_http_api.Failure) {
  let cursor =
    Cursor(
      upper,
      continuation_upper,
      "before",
      upper + 1,
      0,
      0,
      False,
      limit,
      0,
    )
  use page <- result.try(case limit {
    0 -> {
      let older = case upper > 0 || continuation_upper > 0 {
        True -> token(secret, id, "entries", 100, Cursor(..cursor, rows: 100))
        False -> None
      }
      Ok(ProjectedPage([], older, None, upper))
    }
    _ -> project_page(secret, ledger, id, "entries", limit, cursor)
  })
  entries(ledger, id, page)
}

fn projected_entries(
  source: source_pages.SourcePage,
  cursor: Cursor,
  view: String,
) -> List(history_projection.Entry) {
  let entries = history_projection.project(source)
  let entries = case cursor.only_continuations {
    True -> list.filter(entries, fn(entry) { entry.kind == "continuation" })
    False -> entries
  }
  case view {
    "checkpoints" ->
      list.filter(entries, fn(entry) { entry.checkpoint != None })
    _ -> entries
  }
}

fn older_position(
  cursor: Cursor,
  shown: List(history_projection.Entry),
  projected: List(history_projection.Entry),
  skipped: Int,
  source: source_pages.SourcePage,
) -> #(Int, Int) {
  case cursor.direction, shown {
    "before", [first, ..] ->
      case list.drop(projected, skipped - 1) |> list.first, skipped > 0 {
        Ok(before), True if before.position == first.position -> #(
          first.position + 1,
          list.count(list.drop(projected, skipped), fn(entry) {
            entry.position == first.position
          }),
        )
        _, _ -> #(first.position, 0)
      }
    _, _ -> #(
      list.first(source.entries)
        |> result.map(fn(entry) { entry.source.seq })
        |> result.unwrap(cursor.position),
      0,
    )
  }
}

fn newer_token(
  secret: String,
  id: String,
  view: String,
  limit: Int,
  cursor: Cursor,
  source: source_pages.SourcePage,
  end: Int,
  total: Int,
) -> Option(String) {
  let last_position =
    list.last(source.entries)
    |> result.map(fn(entry) { entry.source.seq })
    |> result.unwrap(cursor.position)
  case end < total {
    True -> token(secret, id, view, limit, Cursor(..cursor, entry_offset: end))
    False ->
      case source.more_continuations {
        True -> {
          let after =
            list.last(source.continuations)
            |> result.map(fn(marker) { marker.order })
            |> result.unwrap(cursor.continuation_after)
          token(
            secret,
            id,
            view,
            limit,
            Cursor(
              ..cursor,
              continuation_after: after,
              entry_offset: 0,
              only_continuations: True,
              hidden: 0,
            ),
          )
        }
        False ->
          case source.has_newer {
            True ->
              token(
                secret,
                id,
                view,
                limit,
                Cursor(
                  cursor.upper,
                  cursor.continuation_upper,
                  "after",
                  last_position,
                  list.last(source.continuations)
                    |> result.map(fn(marker) { marker.order })
                    |> result.unwrap(cursor.continuation_after),
                  0,
                  False,
                  limit,
                  0,
                ),
              )
            False -> None
          }
      }
  }
}

/// The newest `limit` entries of a backwards page and how many come before
/// them. A position cut in two is dropped whole, so the older page, which
/// starts before the first shown position, repeats nothing and skips nothing.
fn newest(
  projected: List(history_projection.Entry),
  limit: Int,
) -> #(Int, List(history_projection.Entry)) {
  let skipped = int.max(0, list.length(projected) - limit)
  let tail = list.drop(projected, skipped)
  case skipped, tail {
    0, _ | _, [] -> #(skipped, tail)
    _, [first, ..] -> {
      let cut =
        list.drop(projected, skipped - 1)
        |> list.first
        |> result.map(fn(before) { before.position == first.position })
        |> result.unwrap(False)
      let whole = case cut {
        True ->
          list.drop_while(tail, fn(entry) { entry.position == first.position })
        False -> tail
      }
      case whole {
        [] -> #(skipped, tail)
        _ -> #(list.length(projected) - list.length(whole), whole)
      }
    }
  }
}

/// The cursor a `token` of this session's `view` at `limit` carries, as
/// `token` wrote it.
pub fn cursor_of(
  secret: String,
  id: String,
  view: String,
  limit: Int,
  token: String,
) -> Result(Cursor, sdk_http_api.Failure) {
  use state <- result.try(
    sdk_http_api.page_state(secret, history_binding(id, view, limit), token)
    |> result.replace_error(sdk_http_api.invalid(
      "history continuation does not belong to this view",
    )),
  )
  json.parse(state, history_cursor_decoder())
  |> result.replace_error(sdk_http_api.invalid("invalid history continuation"))
}

pub fn history(
  secret: String,
  storage: Result(store.Store, Refusal),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use query <- result.try(sdk_http_api.decode_query_request(
      req,
      params.decode_get_history_query,
    ))
    use _ <- result.try(case query.before, query.after, query.next {
      None, None, None
      | Some(_), None, None
      | None, Some(_), None
      | None, None, Some(_)
      -> Ok(Nil)
      _, _, _ ->
        Error(sdk_http_api.invalid(
          "choose a history view and only one of before, after or next",
        ))
    })
    use ledger <- result.try(storage |> result.map_error(refusal.failure))
    use _ <- result.try(
      session_lookup.info(storage.host(ledger), id)
      |> result.map_error(refusal.failure),
    )
    use cursor <- result.try(case query.next {
      Some(token) -> cursor_of(secret, id, query.view, query.limit, token)
      None -> {
        use snapshot <- result.try(
          history.snapshot(storage.host(ledger), id)
          |> result.map_error(refusal.unavailable),
        )
        let #(direction, position) = case query.after, query.before {
          Some(position), _ -> #("after", position)
          None, Some(position) -> #("before", position)
          None, None -> #("before", snapshot.upper + 1)
        }
        Ok(Cursor(
          snapshot.upper,
          snapshot.continuation_upper,
          direction,
          position,
          0,
          0,
          False,
          query.limit,
          0,
        ))
      }
    })
    use page <- result.try(project(
      secret,
      ledger,
      id,
      query.view,
      query.limit,
      cursor,
    ))
    Ok(sdk_http_api.reply(200, page))
  }
  http_api.answer(outcome)
}

/// The most entries one batched content read may name.
const content_batch_entries = 200

/// Encoded bytes of parts one batch page carries. Escaping can double a piece
/// of quotes or control characters, so the page stays at half the response
/// limit and the walk stops before it is full.
const content_batch_bytes = 524_288

pub type ContentCursor {
  ContentCursor(entry: Int, part: Int, offset: Int)
}

type ContentSpec {
  ContentSpec(entry_id: String, field: Option(String))
}

fn content_cursor_decoder() -> decode.Decoder(ContentCursor) {
  use entry <- decode.field("entry", decode.int)
  use part <- decode.field("part", decode.int)
  use offset <- decode.field("offset", decode.int)
  decode.success(ContentCursor(entry, part, offset))
}

/// The stored text of one or more history entries or `(entry_id, field)` pairs
/// in one walk. `entries` is comma separated (`id` or `id:field`), in the order
/// requested; image fields stay out. Continuation pages resume at `cursor.entry`
/// without re-projecting earlier entries.
pub fn contents(
  secret: String,
  storage: Result(store.Store, Refusal),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use query <- result.try(sdk_http_api.decode_query_request(
      req,
      params.decode_get_history_content_batch_query,
    ))
    use ledger <- result.try(storage |> result.map_error(refusal.failure))
    use snapshot <- result.try(history_snapshot(ledger, id))
    use specs <- result.try(content_entry_specs(query.entries))
    let raw_key =
      specs
      |> list.map(fn(spec) {
        case spec.field {
          None -> spec.entry_id
          Some(field) -> spec.entry_id <> ":" <> field
        }
      })
      |> string.join(",")
    // One continuation belongs to one set of entries and fields.
    let binding = req.path <> etag.strong(raw_key)
    use cursor <- result.try(case query.next {
      None -> Ok(ContentCursor(0, 0, 0))
      Some(token) -> {
        use state <- result.try(
          sdk_http_api.page_state(secret, binding, token)
          |> result.replace_error(sdk_http_api.invalid(
            "content continuation does not belong to these entries",
          )),
        )
        json.parse(state, content_cursor_decoder())
        |> result.replace_error(sdk_http_api.invalid(
          "invalid content continuation",
        ))
      }
    })
    use #(parts, next) <- result.try(content_walk(
      ledger,
      snapshot,
      id,
      list.drop(specs, cursor.entry),
      None,
      cursor,
      [],
      0,
    ))
    let token = case next {
      None -> None
      Some(cursor) ->
        Some(sdk_http_api.page_token(
          secret,
          binding,
          json.object([
            #("entry", json.int(cursor.entry)),
            #("part", json.int(cursor.part)),
            #("offset", json.int(cursor.offset)),
          ])
            |> json.to_string,
        ))
    }
    Ok(sdk_http_api.reply(
      200,
      wire.encode_entry_content_batch(wire.EntryContentBatch(
        parts:,
        next: token,
      )),
    ))
  }
  http_api.answer(outcome)
}

fn content_entry_specs(
  raw: String,
) -> Result(List(ContentSpec), sdk_http_api.Failure) {
  let invalid =
    sdk_http_api.invalid(
      "entries names history entries (id or id:field), comma separated",
    )
  let items = string.split(raw, ",")
  case list.length(items) <= content_batch_entries {
    False -> Error(invalid)
    True ->
      list.try_map(items, parse_content_spec(_, invalid))
      |> result.map(list.unique)
  }
}

fn parse_content_spec(
  item: String,
  invalid: sdk_http_api.Failure,
) -> Result(ContentSpec, sdk_http_api.Failure) {
  case string.split_once(item, ":") {
    Error(Nil) ->
      case item == "" || scalars.length(item) > 128 {
        True -> Error(invalid)
        False -> Ok(ContentSpec(item, None))
      }
    Ok(#(entry_id, field)) ->
      case
        entry_id == ""
        || scalars.length(entry_id) > 128
        || field == ""
        || scalars.length(field) > 128
      {
        True -> Error(invalid)
        False -> Ok(ContentSpec(entry_id, Some(field)))
      }
  }
}

fn text_parts(
  parts: List(history_projection.Part),
  wanted_field: Option(String),
) -> List(history_projection.Part) {
  list.filter(parts, fn(part) {
    case part, wanted_field {
      history_projection.Image(..), _ -> False
      _, None -> True
      _, Some(field) -> part.field == field
    }
  })
}

/// Serve parts in requested order from `cursor` until the byte budget is spent,
/// loading each entry lazily only when the walk reaches it.
fn content_walk(
  ledger: store.Store,
  snapshot: transcript.Snapshot,
  id: String,
  remaining: List(ContentSpec),
  loaded: Option(#(String, List(history_projection.Part))),
  cursor: ContentCursor,
  kept: List(wire.EntryContentBatchPart),
  used: Int,
) -> Result(
  #(List(wire.EntryContentBatchPart), Option(ContentCursor)),
  sdk_http_api.Failure,
) {
  case remaining {
    [] -> Ok(#(list.reverse(kept), None))
    [spec, ..rest] -> {
      use parts <- result.try(case loaded {
        Some(#(loaded_id, parts)) if loaded_id == spec.entry_id -> Ok(parts)
        _ -> {
          use entry <- result.map(history_entry_in(
            ledger,
            snapshot,
            id,
            spec.entry_id,
          ))
          text_parts(entry.parts, spec.field)
        }
      })
      case list.drop(parts, cursor.part) {
        [] ->
          content_walk(
            ledger,
            snapshot,
            id,
            rest,
            None,
            ContentCursor(cursor.entry + 1, 0, 0),
            kept,
            used,
          )
        [part, ..] ->
          content_walk_part(
            ledger,
            snapshot,
            id,
            remaining,
            #(spec.entry_id, parts),
            part,
            cursor,
            kept,
            used,
          )
      }
    }
  }
}

fn content_walk_part(
  ledger: store.Store,
  snapshot: transcript.Snapshot,
  id: String,
  remaining: List(ContentSpec),
  current: #(String, List(history_projection.Part)),
  part: history_projection.Part,
  cursor: ContentCursor,
  kept: List(wire.EntryContentBatchPart),
  used: Int,
) -> Result(
  #(List(wire.EntryContentBatchPart), Option(ContentCursor)),
  sdk_http_api.Failure,
) {
  use #(field, text) <- result.try(stored_text(ledger, snapshot, id, part))
  use #(piece, next_offset, complete) <- result.try(
    text
    |> result.try(sdk_http_api.content_slice(_, cursor.offset, 262_144))
    |> result.replace_error(
      refusal.failure(refusal.ContentUnavailable("entry content is unavailable")),
    ),
  )
  let content =
    wire.EntryContentBatchPart(
      entry_id: current.0,
      field:,
      offset_bytes: cursor.offset,
      encoding: wire.EntryContentBatchPartEncodingUtf8,
      text: piece,
      complete:,
    )
  let size =
    sdk_http_api.encoded_size(wire.encode_entry_content_batch_part(content))
  case used > 0 && used + size > content_batch_bytes {
    True ->
      Ok(#(
        list.reverse(kept),
        Some(ContentCursor(cursor.entry, cursor.part, cursor.offset)),
      ))
    False -> {
      let following = case complete {
        True -> ContentCursor(cursor.entry, cursor.part + 1, 0)
        False -> ContentCursor(cursor.entry, cursor.part, next_offset)
      }
      content_walk(
        ledger,
        snapshot,
        id,
        remaining,
        Some(current),
        following,
        [content, ..kept],
        used + size,
      )
    }
  }
}

/// A part's field name and stored UTF-8, read from the entry a reference
/// names. Images and unresolved references have no text.
fn stored_text(
  ledger: store.Store,
  snapshot: transcript.Snapshot,
  id: String,
  part: history_projection.Part,
) -> Result(#(String, Result(String, String)), sdk_http_api.Failure) {
  case part {
    history_projection.Reference("arguments", source_id, _) ->
      replay_call_arguments(ledger, snapshot, source_id)
      |> result.map(fn(text) { #("arguments", Ok(text)) })
    history_projection.Reference(field, source_id, _) -> {
      use source <- result.try(history_entry_in(ledger, snapshot, id, source_id))
      list.find(source.parts, fn(part) { part.field == field })
      |> result.map(fn(part) { #(field, part_text(part)) })
      |> result.replace_error(
        refusal.failure(refusal.ContentUnavailable(
          "associated tool content is unavailable",
        )),
      )
    }
    _ -> Ok(#(part.field, part_text(part)))
  }
}

fn replay_call_arguments(
  ledger: store.Store,
  snapshot: transcript.Snapshot,
  source_id: String,
) -> Result(String, sdk_http_api.Failure) {
  let unavailable =
    refusal.failure(refusal.ContentUnavailable(
      "associated tool content is unavailable",
    ))
  use #(pos_text, idx_text) <- result.try(
    string.split_once(source_id, "-call-")
    |> result.replace_error(unavailable),
  )
  use position <- result.try(
    int.parse(pos_text) |> result.replace_error(unavailable),
  )
  use index <- result.try(
    int.parse(idx_text) |> result.replace_error(unavailable),
  )
  use source <- result.try(
    source_pages.read_range(
      ledger,
      source_pages.Range(snapshot, source_pages.After(position - 1), 1, 0),
    )
    |> result.map_error(refusal.unavailable),
  )
  use row <- result.try(
    list.find(source.entries, fn(entry) { entry.source.seq == position })
    |> result.replace_error(unavailable),
  )
  use call <- result.try(
    events.calls(row.entry.input)
    |> list.drop(index)
    |> list.first
    |> result.replace_error(unavailable),
  )
  Ok(json.to_string(transcript.argument_json(call.arguments)))
}

fn part_text(part: history_projection.Part) -> Result(String, String) {
  case part {
    history_projection.Text(_, text) -> Ok(text)
    history_projection.Trace(_, value) ->
      Ok(json.to_string(types.encode_value(value)))
    history_projection.Document(_, value) -> Ok(json.to_string(value))
    history_projection.Image(..) | history_projection.Reference(..) ->
      Error("part has no stored text")
  }
}

fn fitted_image(
  ledger: store.Store,
  image: types.Image,
  bytes: BitArray,
  requested_edge: Option(Int),
) -> #(String, BitArray) {
  let #(mime, width, height, _) = types.image_meta(image)
  case requested_edge {
    Some(edge) if width > edge || height > edge ->
      fit_image_to_edge(ledger, image, mime, bytes, edge)
    _ -> #(mime, bytes)
  }
}

fn fit_image_to_edge(
  ledger: store.Store,
  image: types.Image,
  mime: String,
  bytes: BitArray,
  edge: Int,
) -> #(String, BitArray) {
  case types.image_data(image) {
    types.StoredData(hash:, ..) ->
      case stored_images.thumbnail(ledger, hash, edge) {
        Ok(Some(cached)) -> cached
        Ok(None) | Error(_) ->
          case renderer.fit_webp_bytes(bytes, edge) {
            Ok(#(fitted_mime, fitted_bytes, _, _, _)) -> {
              let _saved =
                stored_images.save_thumbnail(
                  ledger,
                  hash,
                  edge,
                  fitted_mime,
                  fitted_bytes,
                )
              #(fitted_mime, fitted_bytes)
            }
            Error(_) -> #(mime, bytes)
          }
      }
    types.InlineData(_) | types.HeldData(_) ->
      case renderer.fit_webp_bytes(bytes, edge) {
        Ok(#(fitted_mime, fitted_bytes, _, _, _)) -> #(
          fitted_mime,
          fitted_bytes,
        )
        Error(_) -> #(mime, bytes)
      }
  }
}

/// A committed upload, pinned to its input in case history was rewound.
pub fn attachment(
  home: String,
  storage: Result(store.Store, Refusal),
  id: String,
  entry_id: String,
  index: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use query <- result.try(sdk_http_api.parameters(req, ["input_id"]))
    use input <- result.try(case query {
      [#("input_id", value)] if value != "" -> Ok(value)
      _ -> Error(sdk_http_api.invalid("input_id is required"))
    })
    use index <- result.try(case int.parse(index) {
      Ok(n) if n >= 0 && n < uploads.max_files -> Ok(n)
      _ -> Error(sdk_http_api.invalid("invalid attachment index"))
    })
    use ledger <- result.try(storage |> result.map_error(refusal.failure))
    use snapshot <- result.try(history_snapshot(ledger, id))
    use source <- result.try(entry_source(ledger, snapshot, entry_id))
    let missing = refusal.failure(refusal.EntryUnknown)
    use entry <- result.try(
      history_projection.project(source)
      |> list.find(fn(entry) {
        entry.id == entry_id && entry.input_id == Some(input)
      })
      |> result.replace_error(missing),
    )
    use text <- result.try(case source.entries {
      [row] ->
        case row.entry.input {
          types.User(text) | types.UserImage(text, _) -> Ok(text)
          _ -> Error(missing)
        }
      _ -> Error(missing)
    })
    use bytes <- result.map(
      uploads.read(home, id, input, entry.files, text, index)
      |> result.map_error(refusal.failure),
    )
    sdk_http_api.download(bytes)
  }
  http_api.answer(outcome)
}

/// One image field's decoded bytes with its own MIME type, optionally fitted to
/// an `edge` bound (256, 512, or 1024 px) when larger.
pub fn image(
  storage: Result(store.Store, Refusal),
  id: String,
  entry_id: String,
  field: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use query <- result.try(sdk_http_api.decode_query_request(
      req,
      params.decode_get_history_image_query,
    ))
    use headers <- result.try(sdk_http_api.decode_headers(
      req,
      params.decode_get_history_image_headers,
    ))
    let edge = query.edge
    let requested_version = query.v
    use ledger <- result.try(storage |> result.map_error(refusal.failure))
    use entry <- result.try(history_entry(ledger, id, entry_id))
    use image <- result.try(
      list.find_map(entry.parts, fn(part) {
        case part {
          history_projection.Image(key, image) if key == field -> Ok(image)
          _ -> Error(Nil)
        }
      })
      |> result.replace_error(
        refusal.failure(refusal.ContentUnknown("entry image was not found")),
      ),
    )
    let stored_hash = case types.image_data(image) {
      types.StoredData(hash:, ..) -> Some(hash)
      types.InlineData(_) | types.HeldData(_) -> None
    }
    let cache_control = case stored_hash, requested_version {
      Some(hash), Some(version) if hash == version ->
        "private, max-age=31536000, immutable"
      _, _ -> "private, no-cache"
    }
    let stored_tag =
      option.map(stored_hash, fn(hash) { image_etag(hash, image, edge) })
    case stored_tag {
      Some(tag) ->
        case matches_none_match(headers.if_none_match, tag) {
          True ->
            Ok(
              response.new(304)
              |> response.set_header("etag", tag)
              |> response.set_header("cache-control", cache_control)
              |> response.set_header("accept-ranges", "bytes")
              |> response.set_body(mist.Bytes(bytes_tree.new())),
            )
          False ->
            serve_image(ledger, image, edge, headers, Some(tag), cache_control)
        }
      None -> serve_image(ledger, image, edge, headers, None, cache_control)
    }
  }
  http_api.answer(outcome)
}

fn serve_image(
  ledger: store.Store,
  image: types.Image,
  edge: Option(Int),
  headers: params.GetHistoryImageHeaders,
  known_tag: Option(String),
  cache_control: String,
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use bytes <- result.try(
    images.bytes(storage.host(ledger), image)
    |> result.replace_error(
      refusal.failure(refusal.ContentUnavailable("entry image is unavailable")),
    ),
  )
  let #(mime, body) = fitted_image(ledger, image, bytes, edge)
  let tag = option.lazy_unwrap(known_tag, fn() { etag.strong_bytes(body) })
  case known_tag == None && matches_none_match(headers.if_none_match, tag) {
    True ->
      Ok(
        response.new(304)
        |> response.set_header("etag", tag)
        |> response.set_header("cache-control", cache_control)
        |> response.set_header("accept-ranges", "bytes")
        |> response.set_body(mist.Bytes(bytes_tree.new())),
      )
    False -> {
      // a fitted picture is a rendering. a range would index the wrong bytes.
      let selection = case edge, types.media_kind(image) {
        Some(_), types.Picture -> byte_range.Whole
        _, _ ->
          ranged(
            headers.range,
            headers.if_range,
            bit_array.byte_size(body),
            tag,
          )
      }
      let size = int.to_string(bit_array.byte_size(body))
      let response = case selection {
        byte_range.Whole ->
          response.new(200)
          |> response.set_header("content-type", mime)
          |> response.set_body(body)
        byte_range.Part(first:, last:) ->
          response.new(206)
          |> response.set_header("content-type", mime)
          |> response.set_header(
            "content-range",
            "bytes "
              <> int.to_string(first)
              <> "-"
              <> int.to_string(last)
              <> "/"
              <> size,
          )
          |> response.set_body(
            bit_array.slice(body, first, last - first + 1)
            |> result.unwrap(<<>>),
          )
        byte_range.Unsatisfiable ->
          response.new(416)
          |> response.set_header("content-range", "bytes */" <> size)
          |> response.set_body(<<>>)
      }
      Ok(
        response
        |> response.set_header("etag", tag)
        |> response.set_header("cache-control", cache_control)
        |> response.set_header("accept-ranges", "bytes")
        |> response.map(fn(body) { mist.Bytes(bytes_tree.from_bit_array(body)) }),
      )
    }
  }
}

fn image_etag(hash: String, image: types.Image, edge: Option(Int)) -> String {
  let #(_, width, height, _) = types.image_meta(image)
  case edge, types.media_kind(image) {
    Some(bound), types.Picture if width > bound || height > bound ->
      "\"" <> hash <> "-edge-" <> int.to_string(bound) <> "\""
    _, _ -> "\"" <> hash <> "\""
  }
}

fn matches_none_match(if_none_match: Option(String), tag: String) -> Bool {
  case if_none_match {
    None -> False
    Some(header) -> {
      let trimmed = string.trim(header)
      trimmed == "*"
      || list.any(string.split(trimmed, ","), fn(item) {
        let candidate = string.trim(item)
        candidate == tag || candidate == "W/" <> tag
      })
    }
  }
}

/// Safari only plays video from a server that answers byte ranges. An
/// `If-Range` matches only this representation's strong `ETag`; RFC 9110
/// ignores the range on any mismatch.
fn ranged(
  range: Option(String),
  if_range: Option(String),
  size: Int,
  tag: String,
) -> byte_range.Selection {
  case range, if_range {
    Some(range), None -> byte_range.select(range, size)
    Some(range), Some(if_range) ->
      case string.trim(if_range) == tag {
        True -> byte_range.select(range, size)
        False -> byte_range.Whole
      }
    _, _ -> byte_range.Whole
  }
}

fn history_entry(
  ledger: store.Store,
  id: String,
  entry_id: String,
) -> Result(history_projection.Entry, sdk_http_api.Failure) {
  use snapshot <- result.try(history_snapshot(ledger, id))
  history_entry_in(ledger, snapshot, id, entry_id)
}

fn history_snapshot(
  ledger: store.Store,
  id: String,
) -> Result(transcript.Snapshot, sdk_http_api.Failure) {
  use snapshot <- result.try(
    history.snapshot(storage.host(ledger), id)
    |> result.map_error(refusal.unavailable),
  )
  use _ <- result.map(
    session_lookup.info(storage.host(ledger), id)
    |> result.map_error(refusal.failure),
  )
  snapshot
}

fn entry_source(
  ledger: store.Store,
  snapshot: transcript.Snapshot,
  entry_id: String,
) -> Result(source_pages.SourcePage, sdk_http_api.Failure) {
  use position <- result.try(
    string.split(entry_id, "-")
    |> list.first
    |> result.try(int.parse)
    |> result.replace_error(refusal.failure(refusal.EntryUnknown)),
  )
  source_pages.read_range(
    ledger,
    source_pages.Range(snapshot, source_pages.After(position - 1), 1, 0),
  )
  |> result.map_error(refusal.unavailable)
}

fn history_entry_in(
  ledger: store.Store,
  snapshot: transcript.Snapshot,
  id: String,
  entry_id: String,
) -> Result(history_projection.Entry, sdk_http_api.Failure) {
  case entry_id {
    "continue-" <> input_id -> {
      use marker <- result.try(
        source_pages.continuation(ledger, id, input_id)
        |> result.map_error(refusal.unavailable),
      )
      use marker <- result.try(option.to_result(
        marker,
        refusal.failure(refusal.EntryUnknown),
      ))
      Ok(
        history_projection.Entry(
          entry_id,
          marker.position,
          "continuation",
          marker.turn_id,
          Some(marker.input_id),
          marker.timestamp,
          [history_projection.Text("text", marker.display.text)],
          None,
          None,
          None,
          None,
          history_projection.ToolCompleted,
          None,
          None,
          "continue",
          None,
          None,
          [],
        ),
      )
    }
    _ -> {
      use source <- result.try(entry_source(ledger, snapshot, entry_id))
      history_projection.project(source)
      |> list.find(fn(entry) { entry.id == entry_id })
      |> result.replace_error(refusal.failure(refusal.EntryUnknown))
    }
  }
}
