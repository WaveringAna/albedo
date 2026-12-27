//// The prompt a live session keeps while a provider may still cache it, and
//// the prompt its model last knew it by.

import albedo/generated/sql/records/history/conversation_sql
import albedo_sdk/context_block
import albedo_sdk/store
import albedo_sqlite
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// A prompt prefix a live session keeps while it is cached: the system
/// instructions and extension context blocks included in the system prompt.
pub type PinnedPrompt {
  PinnedPrompt(instructions: String, context: List(context_block.ContextBlock))
}

/// What a capability notice does to the prompt the session sends.
pub type PinChange {
  /// Keep sending this one, with its compaction baseline. An existing pin wins
  /// across subsequent reloads.
  Pin(prompt: PinnedPrompt, head: Int)
  /// Send the known prompt from the next request on.
  Release
  /// `Release`, unless the provider may still hold the old prompt at `now`.
  ReleaseIfCold(now: Int)
}

/// The session's pinned prompt, if a capability change left one. A pin whose
/// context cannot be decoded is ignored, so the session uses its current prompt.
pub fn prompt_pin(
  store: store.Store,
  id: String,
) -> Result(Option(#(PinnedPrompt, Int)), String) {
  store.snapshot(store, fn(db) {
    use rows <- result.try(
      conversation_sql.prompt_pin(db: db, id: id)
      |> result.map(
        list.map(_, fn(row) {
          let instructions = row.instructions
          let context = row.context
          let head = row.head
          #(instructions, context, head)
        }),
      ),
    )
    case rows {
      [#(Some(instructions), Some(context), head)] ->
        Ok(
          context_block.unpack(context)
          |> result.map(fn(context) {
            #(PinnedPrompt(instructions, context), head)
          })
          |> option.from_result,
        )
      [_] -> Ok(None)
      _ -> Error("session not found")
    }
  })
}

/// Release the pin. The next request sends another prompt, so how long the old
/// one may stay cached no longer matters. `adopted`, when given, is that prompt
/// and its tools' hash, saved as the known one.
pub fn release_prompt_pin(
  store: store.Store,
  id: String,
  adopted: Option(#(PinnedPrompt, String)),
) -> Result(Nil, String) {
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(clear_prompt_pin_in(db, id))
      case adopted {
        Some(#(prompt, tools)) -> remember_prompt_in(db, id, prompt, tools)
        None -> Ok(Nil)
      }
    })
  })
}

pub fn clear_prompt_pin_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Nil, String) {
  use _ <- result.try(conversation_sql.clear_prompt_pin(db:, session: id))
  conversation_sql.forget_prompt_warmth(db:, session: id)
}

/// Later than any clock: the prompt went to a provider whose cache has no known
/// end.
pub const warm_for_good = 9_007_199_254_740_991

/// Saves that the provider may hold the session's prompt until `until`. A later
/// time already saved stays.
pub fn extend_prompt_warmth(
  store: store.Store,
  id: String,
  until: Int,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.extend_prompt_warmth(
    db: _,
    until:,
    session: id,
  ))
}

/// Whether the provider may still hold the session's prompt at `now`. True when
/// no request has saved an end.
pub fn prompt_warm(
  store: store.Store,
  id: String,
  now: Int,
) -> Result(Bool, String) {
  store.reading(store, prompt_warm_in(_, id, now))
}

pub fn prompt_warm_in(
  db: sqlight.Connection,
  id: String,
  now: Int,
) -> Result(Bool, String) {
  use until <- result.map(
    conversation_sql.prompt_warm_until(db:, session: id)
    |> albedo_sqlite.optional_first,
  )
  case option.flatten(until) {
    Some(until) -> now < until
    None -> True
  }
}

/// The prompt the model last knew the session by, sent or announced in a
/// capability note, and a hash of the tools offered beside it. A prompt
/// prepared afresh after a restart or an unload is compared against it.
pub fn known_prompt(
  store: store.Store,
  id: String,
) -> Result(Option(#(PinnedPrompt, String)), String) {
  store.reading(store, known_prompt_in(_, id))
}

pub fn known_prompt_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(#(PinnedPrompt, String)), String) {
  use rows <- result.map(conversation_sql.known_prompt(db:, session: id))
  case rows {
    [row] ->
      context_block.unpack(row.context)
      |> result.map(fn(context) {
        #(PinnedPrompt(row.instructions, context), row.tools)
      })
      |> option.from_result
    _ -> None
  }
}

/// Saves the known prompt; an unchanged one writes nothing.
pub fn remember_prompt(
  store: store.Store,
  id: String,
  prompt: PinnedPrompt,
  tools: String,
) -> Result(Nil, String) {
  store.writing(store, remember_prompt_in(_, id, prompt, tools))
}

pub fn remember_prompt_in(
  db: sqlight.Connection,
  id: String,
  prompt: PinnedPrompt,
  tools: String,
) -> Result(Nil, String) {
  conversation_sql.remember_prompt(
    db:,
    id: Some(id),
    instructions: prompt.instructions,
    context: context_block.pack(prompt.context),
    tools: Some(tools),
  )
}

/// How many original inputs the session's last prepared request had
/// compaction stand in for: the baseline a pin made after a restart starts at.
pub fn prepared_head(
  store: store.Store,
  id: String,
) -> Result(Option(Int), String) {
  store.reading(store, fn(connection) {
    conversation_sql.prepared_head(db: connection, id: id)
  })
  |> albedo_sqlite.optional_first
}

pub fn save_prepared_head(
  store: store.Store,
  id: String,
  head: Int,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.save_prepared_head(
    db: _,
    prepared_head: Some(head),
    id: id,
  ))
}
