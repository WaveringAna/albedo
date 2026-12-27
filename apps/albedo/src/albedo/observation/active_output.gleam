//// Session-owned provisional output, with bounded memory and leased spill files.

import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/active_output_store.{
  type DraftSegment, type OutputKind, Draft, DraftSegment, SegmentOrigin,
}
import gleam/bool
import gleam/dict
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree

pub opaque type Projection {
  Projection(
    home: String,
    session: String,
    generation: String,
    attempt: Int,
    segments: List(Segment),
    raw: Int,
    encoded: Int,
    pending: Int,
    total: Int,
    run_id: Option(String),
    failure: Option(String),
    high_water: Int,
    next_order: Int,
    draft_dirty: Bool,
    draft_written: Bool,
  )
}

type Segment {
  Segment(
    message_id: String,
    run_id: String,
    kind: OutputKind,
    order: Int,
    bytes: Int,
    elapsed_ms: Option(Int),
    text: String,
    encoded: Int,
    content_id: Option(String),
    pending: String,
  )
}

pub type Snapshot {
  Snapshot(
    message_id: String,
    run_id: String,
    kind: OutputKind,
    bytes: Int,
    elapsed_ms: Option(Int),
    text: Option(String),
    content_id: Option(String),
  )
}

pub fn new(home: String, session: String, generation: String) -> Projection {
  Projection(
    home,
    session,
    generation,
    1,
    [],
    0,
    0,
    0,
    0,
    None,
    None,
    0,
    0,
    False,
    False,
  )
}

/// Sets the committed transcript high-water seq used to tag recovery drafts.
pub fn set_high_water(projection: Projection, high_water: Int) -> Projection {
  Projection(..projection, high_water: high_water)
}

/// Refreshes an active inline recovery draft when `high_water` advances
/// without retiring the in-flight response.
pub fn refresh_draft(projection: Projection, high_water: Int) -> Projection {
  let projection = set_high_water(projection, high_water)
  case projection.draft_written {
    False -> projection
    True -> flush_blocks(Projection(..projection, draft_dirty: True))
  }
}

pub fn namespace(projection: Projection, message_id: String) -> String {
  projection.generation
  <> ":"
  <> int.to_string(projection.attempt)
  <> ":"
  <> message_id
}

/// Each provisional segment's id with its kind.
pub fn kinds(projection: Projection) -> List(#(String, OutputKind)) {
  list.map(projection.segments, fn(segment) {
    #(segment.message_id, segment.kind)
  })
}

/// Storage failures make backfill unavailable; provider execution still commits.
/// A delta for a new segment ends the block before it, whose text then goes
/// to the recovery draft.
pub fn observe(
  projection: Projection,
  run_id: String,
  message_id: String,
  kind: OutputKind,
  text: String,
  elapsed_ms: Option(Int),
) -> Projection {
  let projection = case list.last(projection.segments) {
    Ok(segment) if segment.message_id == message_id -> projection
    _ -> flush_blocks(projection)
  }
  case projection.failure {
    Some(reason) ->
      failed_segment(projection, run_id, message_id, kind, elapsed_ms, reason)
    None ->
      case
        observe_active(projection, run_id, message_id, kind, text, elapsed_ms)
      {
        Ok(updated) -> updated
        Error(reason) ->
          failed_segment(
            projection,
            run_id,
            message_id,
            kind,
            elapsed_ms,
            reason,
          )
      }
  }
}

fn observe_active(
  projection: Projection,
  run_id: String,
  message_id: String,
  kind: OutputKind,
  text: String,
  elapsed_ms: Option(Int),
) -> Result(Projection, String) {
  let total = case projection.run_id == Some(run_id) {
    True -> projection.total + string.code_unit_size(text)
    False -> string.code_unit_size(text)
  }
  use _ <- result.try(case total <= 67_108_864 {
    True -> Ok(Nil)
    False -> Error("active output exceeds the run size limit")
  })
  let existing =
    list.find(projection.segments, fn(segment) {
      segment.message_id == message_id
    })
  use _ <- result.try(case existing, list.length(projection.segments) < 256 {
    Error(_), False -> Error("active output exceeds the segment limit")
    _, _ -> Ok(Nil)
  })
  let segment =
    result.unwrap(
      existing,
      Segment(
        message_id,
        run_id,
        kind,
        projection.next_order,
        0,
        None,
        "",
        2,
        None,
        "",
      ),
    )
  let base =
    Projection(
      ..projection,
      total: total,
      run_id: Some(run_id),
      next_order: case existing {
        Error(_) -> projection.next_order + 1
        Ok(_) -> projection.next_order
      },
      draft_dirty: projection.draft_dirty || text != "",
      encoded: case existing {
        Error(_) -> projection.encoded + 2
        Ok(_) -> projection.encoded
      },
    )
  use #(base, segment) <- result.try(append_segment(
    base,
    segment,
    text,
    elapsed_ms,
  ))
  let segments = replace_segment(existing, base, segment)
  Ok(Projection(..base, segments: segments))
}

fn replace_segment(
  existing: Result(Segment, Nil),
  base: Projection,
  segment: Segment,
) -> List(Segment) {
  case existing {
    Error(_) -> list.append(base.segments, [segment])
    Ok(_) ->
      list.map(base.segments, fn(previous) {
        case previous.message_id == segment.message_id {
          True -> segment
          False -> previous
        }
      })
  }
}

fn failed_segment(
  projection: Projection,
  run_id: String,
  message_id: String,
  kind: OutputKind,
  elapsed_ms: Option(Int),
  reason: String,
) -> Projection {
  let known =
    list.any(projection.segments, fn(segment) {
      segment.message_id == message_id
    })
  let segments = case !known && list.length(projection.segments) < 256 {
    True ->
      list.append(projection.segments, [
        Segment(
          message_id,
          run_id,
          kind,
          projection.next_order,
          0,
          elapsed_ms,
          "",
          0,
          None,
          "",
        ),
      ])
    False -> projection.segments
  }
  Projection(..projection, segments: segments, failure: Some(reason))
}

fn append_segment(
  projection: Projection,
  segment: Segment,
  text: String,
  elapsed_ms: Option(Int),
) -> Result(#(Projection, Segment), String) {
  let bytes = string.code_unit_size(text)
  let next =
    Segment(
      ..segment,
      bytes: segment.bytes + bytes,
      elapsed_ms: case elapsed_ms {
        None -> segment.elapsed_ms
        Some(_) -> elapsed_ms
      },
    )
  case segment.content_id {
    Some(_) ->
      Ok(#(
        Projection(..projection, pending: projection.pending + bytes),
        Segment(..next, pending: segment.pending <> text),
      ))
    None -> {
      let encoded =
        string_tree.byte_size(json.to_string_tree(json.string(text))) - 2
      let raw = projection.raw + bytes
      let size = projection.encoded + encoded
      case raw <= 65_536 && size <= 65_536 {
        True ->
          Ok(#(
            Projection(..projection, raw: raw, encoded: size),
            Segment(
              ..next,
              text: segment.text <> text,
              encoded: segment.encoded + encoded,
            ),
          ))
        False -> spill_segment(projection, segment, next, text)
      }
    }
  }
}

fn spill_segment(
  projection: Projection,
  segment: Segment,
  next: Segment,
  text: String,
) -> Result(#(Projection, Segment), String) {
  use content_id <- result.try(active_output_store.create(
    projection.home,
    projection.session,
    SegmentOrigin(
      segment.run_id,
      segment.message_id,
      segment.kind,
      segment.order,
      projection.high_water,
      True,
    ),
  ))
  case
    active_output_store.append(
      projection.home,
      content_id,
      0,
      segment.text <> text,
    )
  {
    Error(reason) -> {
      active_output_store.release(projection.home, content_id)
      Error(reason)
    }
    Ok(_) ->
      Ok(#(
        Projection(
          ..projection,
          raw: projection.raw - string.code_unit_size(segment.text),
          encoded: projection.encoded - segment.encoded,
        ),
        Segment(..next, text: "", encoded: 0, content_id: Some(content_id)),
      ))
  }
}

fn flush(projection: Projection) -> Result(Projection, String) {
  use segments <- result.try(
    list.try_map(projection.segments, fn(segment) {
      case segment.content_id {
        None -> Ok(segment)
        Some(content_id) -> {
          use _ <- result.try(active_output_store.append(
            projection.home,
            content_id,
            segment.bytes - string.code_unit_size(segment.pending),
            segment.pending,
          ))
          Ok(Segment(..segment, pending: ""))
        }
      }
    }),
  )
  Ok(Projection(..projection, segments: segments, pending: 0))
}

/// Absolute append offsets make flushing an immutable capture idempotent.
pub fn capture(projection: Projection) -> Result(List(Snapshot), Refusal) {
  capture_segments(projection)
  |> result.replace_error(refusal.ActiveOutputUnavailable)
}

fn capture_segments(projection: Projection) -> Result(List(Snapshot), String) {
  use _ <- result.try(case projection.failure {
    None -> Ok(Nil)
    Some(reason) -> Error(reason)
  })
  use flushed <- result.try(flush(projection))
  list.try_map(flushed.segments, fn(segment) {
    use _ <- result.try(case segment.content_id {
      None -> Ok(Nil)
      Some(content_id) ->
        active_output_store.lease(
          projection.home,
          projection.session,
          content_id,
        )
    })
    Ok(Snapshot(
      segment.message_id,
      segment.run_id,
      segment.kind,
      segment.bytes,
      segment.elapsed_ms,
      case segment.content_id {
        None -> Some(segment.text)
        Some(_) -> None
      },
      segment.content_id,
    ))
  })
}

/// Each segment's kind, whole text, and thinking time, in arrival order,
/// reading spilled text back from its file.
pub fn contents(
  projection: Projection,
) -> Result(List(#(OutputKind, String, Option(Int))), String) {
  use snapshots <- result.try(
    capture(projection) |> result.map_error(refusal.explain),
  )
  list.try_map(snapshots, fn(snapshot) {
    case snapshot.text, snapshot.content_id {
      Some(text), _ -> Ok(text)
      None, Some(content_id) ->
        read_whole(projection, content_id, 0, snapshot.bytes, string_tree.new())
      None, None -> Ok("")
    }
    |> result.map(fn(text) { #(snapshot.kind, text, snapshot.elapsed_ms) })
  })
}

fn read_whole(
  projection: Projection,
  content_id: String,
  offset: Int,
  cutoff: Int,
  read_so_far: string_tree.StringTree,
) -> Result(String, String) {
  use <- bool.lazy_guard(when: offset >= cutoff, return: fn() {
    Ok(string_tree.to_string(read_so_far))
  })
  use #(text, next, done) <- result.try(
    active_output_store.read(
      projection.home,
      projection.session,
      content_id,
      offset,
      262_144,
      cutoff,
    )
    |> result.map_error(fn(failure) {
      case failure {
        active_output_store.Expired -> "active_output_expired"
        active_output_store.InsideCharacter ->
          "active output offset is inside a character"
        active_output_store.Unreadable -> "active output content is unavailable"
      }
    }),
  )
  let read_so_far = string_tree.append(read_so_far, text)
  case done || next <= offset {
    True -> Ok(string_tree.to_string(read_so_far))
    False -> read_whole(projection, content_id, next, cutoff, read_so_far)
  }
}

/// Writes what streamed since the last flush, once a block ends: inline
/// segments to the crash-recovery draft, spilled ones to their files. Nothing
/// reaches the disk while a block streams.
pub fn flush_blocks(projection: Projection) -> Projection {
  case projection.draft_dirty, projection.run_id {
    False, _ | _, None -> projection
    True, Some(run_id) -> {
      let #(segments, flushed_bytes, inline) =
        list.fold(projection.segments, #([], 0, []), fn(acc, segment) {
          flush_segment(projection.home, acc, segment)
        })
      let draft_written = sync_draft(projection, run_id, inline)
      Projection(
        ..projection,
        segments: list.reverse(segments),
        pending: int.max(0, projection.pending - flushed_bytes),
        draft_dirty: False,
        draft_written: draft_written,
      )
    }
  }
}

fn flush_segment(
  home: String,
  acc: #(List(Segment), Int, List(DraftSegment)),
  segment: Segment,
) -> #(List(Segment), Int, List(DraftSegment)) {
  let #(rev_segments, flushed, inline) = acc
  case segment.content_id {
    Some(content_id) if segment.pending != "" ->
      case
        active_output_store.append(
          home,
          content_id,
          segment.bytes - string.code_unit_size(segment.pending),
          segment.pending,
        )
      {
        Ok(_) -> #(
          [Segment(..segment, pending: ""), ..rev_segments],
          flushed + string.code_unit_size(segment.pending),
          inline,
        )
        Error(_) -> #([segment, ..rev_segments], flushed, inline)
      }
    None if segment.text != "" -> #([segment, ..rev_segments], flushed, [
      DraftSegment(
        segment.message_id,
        segment.order,
        segment.kind,
        segment.text,
      ),
      ..inline
    ])
    _ -> #([segment, ..rev_segments], flushed, inline)
  }
}

fn sync_draft(
  projection: Projection,
  run_id: String,
  inline_texts: List(DraftSegment),
) -> Bool {
  case inline_texts {
    [] -> {
      case projection.draft_written {
        True ->
          active_output_store.clear_draft(projection.home, projection.session)
        False -> Nil
      }
      False
    }
    items ->
      active_output_store.save_draft(
        projection.home,
        projection.session,
        Draft(run_id, projection.high_water, list.reverse(items)),
      )
      |> result.is_ok
  }
}

/// Unretired output recovered from disk for one session at `high_water`: each
/// segment's kind and text, in arrival order.
pub type CrashRecovery {
  CrashRecovery(
    run_id: String,
    segments: List(#(OutputKind, String)),
    ids: List(String),
  )
}

/// Loads and merges the inline draft and spilled segments matching
/// `high_water`.
pub fn recover(
  home: String,
  session: String,
  high_water: Int,
) -> CrashRecovery {
  let #(draft_run, draft_segments) = case
    active_output_store.load_draft(home, session)
  {
    Some(Draft(run_id, hw, segments)) if hw == high_water -> #(run_id, segments)
    _ -> #("", [])
  }
  let spill_segments =
    active_output_store.list_session_metas(home, session)
    |> list.filter_map(fn(meta) {
      case meta.recoverable && meta.high_water == high_water, meta.kind {
        True, Some(kind) ->
          Ok(#(
            meta.id,
            meta.run_id,
            meta.message_id,
            #(meta.order, kind, active_output_store.read_all(home, meta.id)),
          ))
        _, _ -> Error(Nil)
      }
    })
  let run_id = case draft_run, spill_segments {
    "", [#(_, id, _, _), ..] -> id
    id, _ -> id
  }
  let ids = list.map(spill_segments, fn(item) { item.0 })
  let by_id =
    list.fold(draft_segments, dict.new(), fn(acc, segment) {
      dict.insert(acc, segment.message_id, #(
        segment.order,
        segment.kind,
        segment.text,
      ))
    })
  let by_id =
    list.fold(spill_segments, by_id, fn(acc, item) {
      dict.insert(acc, item.2, item.3)
    })
  let segments =
    by_id
    |> dict.values
    |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
    |> list.map(fn(item) { #(item.1, item.2) })
  CrashRecovery(run_id, segments, ids)
}

/// Releases recovery artifacts for `session` after recovery finishes or is unneeded.
pub fn finish_recovery(
  home: String,
  session: String,
  ids: List(String),
) -> Nil {
  active_output_store.finish_recovery(home, session, ids)
}

pub fn retire(projection: Projection) -> Projection {
  case projection.draft_written {
    True -> active_output_store.clear_draft(projection.home, projection.session)
    False -> Nil
  }
  list.each(projection.segments, fn(segment) {
    case segment.content_id {
      None -> Nil
      Some(content_id) ->
        active_output_store.release(projection.home, content_id)
    }
  })
  Projection(
    ..projection,
    segments: [],
    raw: 0,
    encoded: 0,
    pending: 0,
    failure: None,
    next_order: 0,
    draft_dirty: False,
    draft_written: False,
  )
}

pub fn retry(projection: Projection) -> Projection {
  Projection(..retire(projection), attempt: projection.attempt + 1)
}
