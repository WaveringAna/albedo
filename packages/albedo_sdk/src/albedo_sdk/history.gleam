//// Bounded observations of durable session history. The daemon owns the
//// writes; these reads only observe committed rows. Callers keep the captured
//// boundary through every related range read. Core runs the statements on
//// its `sessions` and `transcript` tables (`core_tables.Sessions` and
//// `core_tables.Transcript`); this module checks the caller's capabilities
//// and session rule first, and keeps every read of one answer in the
//// snapshot it shared before.

import albedo_model as types
import albedo_sdk/conversation_text
import albedo_sdk/core_tables
import albedo_sdk/image_fit
import albedo_sdk/images
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/transcript.{Continue, ImageBefore, ImageFound, Stop}
import albedo_sdk/transcript_codec
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Info =
  session_info.Info

pub type Snapshot =
  transcript.Snapshot

pub type SourceStats =
  transcript.SourceStats

pub type FoldStep(a) =
  transcript.FoldStep(a)

pub type UploadedImage =
  transcript.UploadedImage

fn sessions_of(ledger: storage.Storage) -> core_tables.Sessions {
  storage.core(ledger).sessions
}

fn transcript_of(ledger: storage.Storage) -> core_tables.Transcript {
  storage.core(ledger).transcript
}

// Only for rows the caller may read. The codec binds each reader to its
// image hash. Use the turn loader's closure so equal inputs compare equal
// even when the strategy's handle is scoped to one session.
fn payload_reader(
  ledger: storage.Storage,
) -> fn(String) -> Result(String, Nil) {
  images.reader(storage.host(storage.ledger(ledger)))
}

/// Session metadata without allocating or waking a runtime.
pub fn get(ledger: storage.Storage, session: String) -> Result(Info, String) {
  use found <- result.try(find(ledger, session))
  option.to_result(found, "session not found")
}

/// Session metadata, or None when absent or still importing.
pub fn find(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(Info), String) {
  use _ <- result.try(permitted(ledger, "get", session))
  storage.snapshot(ledger, sessions_of(ledger).info(_, session))
}

/// Sessions in workspace activity order, with the family display name ("" for
/// a root). An empty workspace includes all sessions; importing sessions are
/// excluded. Optional filters retain open (including idle) sessions and roots
/// without family membership, before a caller searches or paginates.
pub fn sessions(
  ledger: storage.Storage,
  workspace: String,
  open_only: Bool,
  top_level_only: Bool,
) -> Result(List(#(Info, String)), String) {
  use _ <- result.try(storage.permit(ledger, "albedo_sdk/history", "sessions"))
  storage.reading(ledger, sessions_of(ledger).listing(
    _,
    workspace,
    open_only,
    top_level_only,
  ))
}

/// The editor identity recorded for the session, without resolving its lease:
/// the overlay identities an ACP session requires, as stored JSON, or None
/// when the session is not an ACP session.
pub fn acp_marker(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(permitted(ledger, "acp_marker", session))
  storage.snapshot(ledger, sessions_of(ledger).acp_marker(_, session))
}

/// Capture this session's transcript and continuation append boundaries.
/// Reuse the returned snapshot for related reads instead of recapturing it.
pub fn snapshot(
  ledger: storage.Storage,
  session: String,
) -> Result(Snapshot, String) {
  use _ <- result.try(permitted(ledger, "snapshot", session))
  storage.reading(ledger, transcript_of(ledger).snapshot(_, session))
}

/// Run related transcript and extension reads in one snapshot checkout for
/// `session`, checked once against `History`.
pub fn in_snapshot(
  ledger: storage.Storage,
  session: String,
  run: fn(sqlight.Connection, Snapshot, fn(Int) -> Result(SourceStats, String)) ->
    Result(a, String),
) -> Result(a, String) {
  use _ <- result.try(permitted(ledger, "in_snapshot", session))
  let transcript = transcript_of(ledger)
  storage.snapshot(ledger, fn(db) {
    use snap <- result.try(transcript.snapshot(db, session))
    run(db, snap, transcript.source_stats(db, snap, _))
  })
}

/// Measure user and image-fit rows through the captured boundary.
/// `covered` is the last covered sequence. Return the newest covered user
/// sequence, whether any row remains uncovered, and the count of uncovered
/// user rows.
pub fn source_stats(
  ledger: storage.Storage,
  snapshot: Snapshot,
  covered: Int,
) -> Result(SourceStats, String) {
  use _ <- result.try(permitted(ledger, "source_stats", snapshot.session))
  storage.snapshot(ledger, transcript_of(ledger).source_stats(
    _,
    snapshot,
    covered,
  ))
}

/// Find the `nth` user or image-fit row counting backward from the snapshot.
/// Pass 1 for the newest. Return `None` when there are fewer rows. User rows
/// are counted as `source_stats` counts them.
pub fn latest_user_seq(
  ledger: storage.Storage,
  snapshot: Snapshot,
  nth: Int,
) -> Result(Option(Int), String) {
  use _ <- result.try(permitted(ledger, "latest_user_seq", snapshot.session))
  storage.reading(ledger, transcript_of(ledger).latest_user_seq(
    _,
    snapshot.session,
    snapshot.upper,
    nth,
  ))
}

/// Return the first and last transcript sequences strictly before `seq`,
/// or `None` when empty. This uses the snapshot's session ID but does not clamp
/// `seq` to its upper bound; the caller must choose a boundary within the snapshot.
pub fn rows_before(
  ledger: storage.Storage,
  snapshot: Snapshot,
  seq: Int,
) -> Result(Option(#(Int, Int)), String) {
  use _ <- result.try(permitted(ledger, "rows_before", snapshot.session))
  storage.reading(ledger, transcript_of(ledger).rows_before(
    _,
    snapshot.session,
    seq,
  ))
}

/// The sequences of `session`'s first `limit` transcript rows after
/// `after`, in order. A caller that pages rows reads their identities here
/// and bounds its next `fold_sources` by the last one.
pub fn seqs(
  ledger: storage.Storage,
  session: String,
  after: Int,
  limit: Int,
) -> Result(List(Int), String) {
  use _ <- result.try(permitted(ledger, "seqs", session))
  storage.reading(ledger, transcript_of(ledger).seqs(_, session, after, limit))
}

/// `seqs`, run on an existing connection so callers can verify transcript row
/// ownership inside the same transaction as their own writes.
pub fn seqs_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
  session: String,
  after: Int,
  limit: Int,
) -> Result(List(Int), String) {
  use _ <- result.try(permitted(ledger, "seqs_in", session))
  transcript_of(ledger).seqs(db, session, after, limit)
}

/// Read attributed conversation text through the captured upper boundary.
/// `after` is exclusive. Resume at the returned page's `through`, even when
/// it only examined tool calls, internal notes or unattributed legacy rows.
pub fn conversation_page(
  ledger: storage.Storage,
  snapshot: Snapshot,
  after: Int,
  limit: Int,
) -> Result(conversation_text.Page, String) {
  use _ <- result.try(permitted(ledger, "conversation_page", snapshot.session))
  storage.snapshot(ledger, transcript_of(ledger).conversation_page(
    _,
    snapshot,
    after,
    limit,
  ))
}

/// When each of `ranges` of `session`'s transcript was written, in one read
/// snapshot: for a range `#(first, last)` of sequences, the timestamp of
/// the first row at or after `first` and of the last row at or before
/// `last`, in Unix milliseconds. A range without both is `None`. The
/// answers follow the order of `ranges`.
pub fn spans(
  ledger: storage.Storage,
  session: String,
  ranges: List(#(Int, Int)),
) -> Result(List(Option(#(Int, Int))), String) {
  use _ <- result.try(permitted(ledger, "spans", session))
  let transcript = transcript_of(ledger)
  storage.snapshot(ledger, fn(db) {
    list.try_map(ranges, transcript.span(db, session, _))
  })
}

/// Whether a person pinned `session`, and how many prompt tokens its latest
/// request used, when it recorded any.
pub type ContextUse =
  session_info.ContextUse

/// `session`'s pin and context use, or `None` when it has no row.
pub fn context_use(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(ContextUse), String) {
  use _ <- result.try(permitted(ledger, "context_use", session))
  storage.reading(ledger, sessions_of(ledger).context_use(_, session))
}

type FitSchedule =
  List(#(Int, image_fit.Replacements))

/// Fold chronologically inside the captured boundary. Stop avoids the next page;
/// image fits up to that boundary still apply to the selected earlier rows.
pub fn fold_sources(
  ledger: storage.Storage,
  snapshot: Snapshot,
  first: Int,
  last: Int,
  acc: a,
  step: fn(a, transcript.SourcedEntry) -> FoldStep(a),
) -> Result(a, String) {
  use _ <- result.try(permitted(ledger, "fold_sources", snapshot.session))
  use <- bool.guard(first > int.min(last, snapshot.upper), Ok(acc))
  let read = payload_reader(ledger)
  use fits <- result.try(
    storage.reading(ledger, transcript_of(ledger).image_fits(
      _,
      snapshot.session,
      first,
      snapshot.upper,
    )),
  )
  use #(schedule, replacements) <- result.try(
    list.try_fold(fits, #([], image_fit.replacements()), fn(acc, row) {
      use fit <- result.try(
        transcript_codec.unpack_fit(row.1, read)
        |> result.replace_error("corrupt image fit row"),
      )
      let replacements = image_fit.add(acc.1, fit)
      Ok(#([#(row.0, acc.1), ..acc.0], replacements))
    }),
  )
  fold_source_pages(
    ledger,
    snapshot,
    first - 1,
    int.min(last, snapshot.upper),
    acc,
    step,
    schedule,
    replacements,
  )
}

fn fold_source_pages(
  ledger: storage.Storage,
  snapshot: Snapshot,
  after: Int,
  upper: Int,
  acc: a,
  step: fn(a, transcript.SourcedEntry) -> FoldStep(a),
  schedule: FitSchedule,
  replacements: image_fit.Replacements,
) -> Result(a, String) {
  let transcript = transcript_of(ledger)
  // Image readers outlive this snapshot, so each opens its own read rather
  // than reusing the loaned connection.
  let read = payload_reader(ledger)
  use rows <- result.try(
    storage.snapshot(ledger, fn(db) {
      use rows <- result.try(transcript.sources(
        db,
        snapshot.session,
        after,
        upper,
        source_page_rows,
      ))
      list.try_map(rows, transcript_codec.sourced_entry(
        snapshot.session,
        _,
        read,
      ))
    }),
  )
  case list.reverse(rows) {
    [] -> Ok(acc)
    [last, ..] ->
      case fold_source_rows(rows, acc, step, schedule, replacements) {
        Stop(#(acc, _, _)) -> Ok(acc)
        Continue(#(acc, schedule, replacements)) -> {
          fold_source_pages(
            ledger,
            snapshot,
            last.source.seq,
            upper,
            acc,
            step,
            schedule,
            replacements,
          )
        }
      }
  }
}

/// Rows per page of `fold_sources`.
const source_page_rows = 128

fn fold_source_rows(
  rows: List(transcript.SourcedEntry),
  acc: a,
  step: fn(a, transcript.SourcedEntry) -> FoldStep(a),
  schedule: FitSchedule,
  replacements: image_fit.Replacements,
) -> FoldStep(#(a, FitSchedule, image_fit.Replacements)) {
  case rows {
    [] -> Continue(#(acc, schedule, replacements))
    [row, ..rest] -> {
      let #(schedule, replacements) =
        advance_fits(schedule, replacements, row.source.seq)
      let entry = row.entry
      let row =
        transcript.SourcedEntry(
          ..row,
          entry: transcript.Entry(
            ..entry,
            input: image_fit.apply_replacements(entry.input, replacements),
          ),
        )
      case step(acc, row) {
        Stop(acc) -> Stop(#(acc, schedule, replacements))
        Continue(acc) ->
          fold_source_rows(rest, acc, step, schedule, replacements)
      }
    }
  }
}

fn advance_fits(
  schedule: FitSchedule,
  replacements: image_fit.Replacements,
  seq: Int,
) -> #(FitSchedule, image_fit.Replacements) {
  case schedule {
    [#(at, next), ..rest] if at <= seq -> advance_fits(rest, next, seq)
    _ -> #(schedule, replacements)
  }
}

/// Decode a stored transcript payload with lazy image payload reads.
/// Do not call inside a store callback.
pub fn read_input(
  ledger: storage.Storage,
  payload: BitArray,
) -> Result(types.Input, Nil) {
  use _ <- result.try(
    storage.permit(ledger, "albedo_sdk/history", "read_input")
    |> result.replace_error(Nil),
  )
  transcript_codec.unpack(payload, payload_reader(ledger))
}

/// Rows per page of the uploaded image search.
const upload_page_rows = 64

/// Read one bounded page of original user uploads; ImageBefore resumes the scan.
/// With no position, find the newest user row that contains images; later
/// image-fit rows do not replace the original bytes. Payload readers run after
/// the row snapshot has closed.
pub fn uploaded_image(
  ledger: storage.Storage,
  session: String,
  position: Option(Int),
  index: Int,
  before: Int,
) -> Result(UploadedImage, String) {
  use _ <- result.try(permitted(ledger, "uploaded_image", session))
  use <- bool.guard(index < 0, Error("image index must be nonnegative"))
  case position {
    None -> latest_uploaded_images(ledger, session, before, index)
    Some(position) -> {
      use found <- result.try(
        storage.reading(ledger, transcript_of(ledger).user_payload(
          _,
          session,
          position,
        )),
      )
      use payload <- result.try(option.to_result(
        found,
        "uploaded image not found",
      ))
      use uploaded <- result.try(
        user_images(ledger, payload)
        |> result.replace_error("uploaded image not found"),
      )
      uploaded_image_at(uploaded, index)
    }
  }
}

fn uploaded_image_at(
  uploaded: List(types.Image),
  index: Int,
) -> Result(UploadedImage, String) {
  uploaded
  |> list.drop(index)
  |> list.first
  |> result.map(ImageFound)
  |> result.replace_error("uploaded image not found")
}

// Bound each host call to one page. Python resumes the search between awaits,
// so cancelling its cell cannot leave an unbounded host worker scanning history.
fn latest_uploaded_images(
  ledger: storage.Storage,
  session: String,
  before: Int,
  index: Int,
) -> Result(UploadedImage, String) {
  // The tag only selects candidates: prose can contain it, and legacy uploads
  // can still have inline bytes. Decode each candidate before accepting it.
  use rows <- result.try(
    storage.reading(ledger, transcript_of(ledger).uploads(
      _,
      session,
      before,
      upload_page_rows,
    )),
  )
  let full = list.length(rows) == upload_page_rows
  use uploaded <- result.try(uploaded_images_in(ledger, session, rows))
  case uploaded {
    Some(images) -> uploaded_image_at(images, index)
    None ->
      case list.last(rows) {
        Ok(seq) if full -> Ok(ImageBefore(seq))
        _ -> Error("uploaded image not found")
      }
  }
}

// Only row identities are paged. One payload at a time is loaded and decoded,
// rather than retaining a page of potentially large user messages.
fn uploaded_images_in(
  ledger: storage.Storage,
  session: String,
  positions: List(Int),
) -> Result(Option(List(types.Image)), String) {
  case positions {
    [] -> Ok(None)
    [position, ..rest] -> {
      use found <- result.try(
        storage.reading(ledger, transcript_of(ledger).user_payload(
          _,
          session,
          position,
        )),
      )
      case option.to_result(found, Nil) |> result.try(user_images(ledger, _)) {
        Ok(images) -> Ok(Some(images))
        Error(_) -> uploaded_images_in(ledger, session, rest)
      }
    }
  }
}

fn user_images(
  ledger: storage.Storage,
  payload: BitArray,
) -> Result(List(types.Image), Nil) {
  use input <- result.try(transcript_codec.unpack(
    payload,
    payload_reader(ledger),
  ))
  case input {
    types.UserImage(_, [_, ..] as images) -> Ok(images)
    _ -> Error(Nil)
  }
}

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(ledger, "albedo_sdk/history", function, session)
}
