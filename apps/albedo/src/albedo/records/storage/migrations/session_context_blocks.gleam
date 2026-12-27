//// Rewrites the saved prompts of sessions made before context blocks were
//// stored as names and bodies. The old rows hold rendered inputs, so this
//// reads the `<extension-context>` frame once and keeps the name and body.

import albedo/generated/sql/records/storage/migrations/session_context_blocks_sql
import albedo_bytes/scalars
import albedo_model as types
import albedo_sdk/context_block.{type ContextBlock, ContextBlock}
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import sqlight

/// Converts each saved prompt whose context is not yet JSON. A context that
/// cannot be read stays as it is: readers ignore it, as they always have.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  pages(ledger, "", "")
}

const page_rows = 16

fn pages(
  ledger: store.Store,
  after_session: String,
  after_kind: String,
) -> Result(Nil, String) {
  use next <- result.try(
    store.query(ledger, fn(db) {
      store.transaction(db, fn() {
        use rows <- result.try(session_context_blocks_sql.old_contexts(
          db:,
          after_session:,
          after_kind:,
          limit: page_rows,
        ))
        use _ <- result.try(list.try_each(rows, rewrite(db, _)))
        Ok(case list.last(rows) {
          Ok(row) -> Some(#(row.session, row.kind))
          Error(_) -> None
        })
      })
    }),
  )
  // The cursor follows every visited row, including contexts that cannot decode.
  case next {
    None -> Ok(Nil)
    Some(#(session, kind)) -> pages(ledger, session, kind)
  }
}

fn rewrite(
  db: sqlight.Connection,
  row: session_context_blocks_sql.OldContextsRow,
) -> Result(Nil, String) {
  case transcript_codec.unpack_list(row.context, fn(_) { Error(Nil) }) {
    Error(Nil) -> Ok(Nil)
    Ok(inputs) ->
      session_context_blocks_sql.rewrite_context(
        db:,
        context: context_block.pack(blocks(inputs)),
        session: row.session,
        kind: row.kind,
      )
  }
}

fn blocks(inputs: List(types.Input)) -> List(ContextBlock) {
  list.filter_map(inputs, fn(input) {
    case input {
      types.User(text) -> Ok(block(text))
      _ -> Error(Nil)
    }
  })
}

/// An extension's block read out of its frame; any other text is the
/// APPEND_SYSTEM.md text.
fn block(text: String) -> ContextBlock {
  let opening = "<extension-context name=\""
  let closing = "\n</extension-context>"
  case string.ends_with(text, closing), string.split_once(text, opening) {
    True, Ok(#("", framed)) ->
      case string.split_once(framed, "\">\n") {
        Ok(#(name, rest)) ->
          ContextBlock(
            name,
            scalars.take(rest, scalars.length(rest) - scalars.length(closing)),
          )
        Error(Nil) -> ContextBlock(context_block.append_system, text)
      }
    _, _ -> ContextBlock(context_block.append_system, text)
  }
}
