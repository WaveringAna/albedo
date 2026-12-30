//// Compresses the prompts saved before `session_prompts` had columns for frames.

import albedo/generated/sql/records/storage/migrations/session_prompt_frames_sql
import albedo/records/storage/stored_prompt
import albedo_sdk/store
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// Adds the frame columns. Schema setup runs this, so every later reader and
/// writer of the table finds them.
pub fn add_columns(db: sqlight.Connection) -> Result(Nil, String) {
  session_prompt_frames_sql.add_columns(db:) |> result.replace(Nil)
}

/// Compresses each saved prompt once per home, 16 rows per transaction, and
/// returns how many rows it rewrote. An interrupted run starts over and skips
/// the rows it had compressed.
pub fn run(ledger: store.Store, _backup: String) -> Result(Int, String) {
  use applied <- result.try(
    store.reading(ledger, session_prompt_frames_sql.applied(db: _)),
  )
  case applied {
    [] -> pages(ledger, "", "", 0)
    _ -> Ok(0)
  }
}

const page_rows = 16

fn pages(
  ledger: store.Store,
  after_session: String,
  after_kind: String,
  rewritten: Int,
) -> Result(Int, String) {
  use #(count, next) <- result.try(
    store.query(ledger, fn(db) {
      store.transaction(db, fn() { page(db, after_session, after_kind) })
    }),
  )
  let rewritten = rewritten + count
  case next {
    None -> Ok(rewritten)
    Some(#(session, kind)) -> pages(ledger, session, kind, rewritten)
  }
}

/// Compresses one page. Returns the rows it rewrote and the last row it
/// visited, or records completion when there was none.
fn page(
  db: sqlight.Connection,
  after_session: String,
  after_kind: String,
) -> Result(#(Int, Option(#(String, String))), String) {
  use rows <- result.try(session_prompt_frames_sql.plain_prompts(
    db:,
    after_session:,
    after_kind:,
    limit: page_rows,
  ))
  case list.last(rows) {
    Error(Nil) ->
      session_prompt_frames_sql.mark_applied(db:) |> result.replace(#(0, None))
    Ok(last) -> {
      use count <- result.map(
        list.try_fold(rows, 0, fn(count, row) {
          use changed <- result.map(rewrite(db, row))
          case changed {
            True -> count + 1
            False -> count
          }
        }),
      )
      #(count, Some(#(last.session, last.kind)))
    }
  }
}

fn rewrite(
  db: sqlight.Connection,
  row: session_prompt_frames_sql.PlainPromptsRow,
) -> Result(Bool, String) {
  let kind = case row.kind {
    "pinned" -> stored_prompt.Pinned
    _ -> stored_prompt.Known
  }
  case stored_prompt.pack(kind, row.instructions, row.context) {
    stored_prompt.StoredPrompt(
      instructions_packed: None,
      context_packed: None,
      ..,
    ) -> Ok(False)
    stored -> {
      session_prompt_frames_sql.pack_prompt(
        db:,
        instructions: stored.instructions,
        instructions_packed: stored.instructions_packed,
        context: stored.context,
        context_packed: stored.context_packed,
        session: row.session,
        kind: row.kind,
      )
      |> result.replace(True)
    }
  }
}
