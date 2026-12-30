//// The prompt a live session keeps while a provider may still cache it, and
//// the prompt its model last knew it by.

import albedo/generated/sql/records/history/conversation_sql
import albedo/records/storage/stored_prompt
import albedo_sdk/context_block
import albedo_sdk/store
import albedo_sqlite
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
/// context is in another format is ignored, so the session uses its current
/// prompt. A damaged pin is an error.
pub fn prompt_pin(
  store: store.Store,
  id: String,
) -> Result(Option(#(PinnedPrompt, Int)), String) {
  store.snapshot(store, fn(db) {
    use rows <- result.try(conversation_sql.prompt_pin(db:, id:))
    case rows {
      [
        conversation_sql.PromptPinRow(
          instructions: Some(instructions),
          instructions_packed:,
          context: Some(context),
          context_packed:,
          head:,
        ),
      ] ->
        stored_prompt.StoredPrompt(
          instructions:,
          instructions_packed:,
          context:,
          context_packed:,
        )
        |> read_prompt
        |> result.map(option.map(_, fn(prompt) { #(prompt, head) }))
      [_] -> Ok(None)
      _ -> Error("session not found")
    }
  })
}

/// `None` for a context that is not a list of blocks.
fn read_prompt(
  stored: stored_prompt.StoredPrompt,
) -> Result(Option(PinnedPrompt), String) {
  use #(instructions, context) <- result.map(stored_prompt.unpack(stored))
  context_block.unpack(context)
  |> result.map(PinnedPrompt(instructions, _))
  |> option.from_result
}

/// Pins `prompt` with its compaction baseline. An existing pin stays.
pub fn pin_prompt_in(
  db: sqlight.Connection,
  id: String,
  prompt: PinnedPrompt,
  head: Int,
) -> Result(Nil, String) {
  let stored = store_prompt(stored_prompt.Pinned, prompt)
  conversation_sql.append_capability_update(
    db:,
    session: id,
    instructions: stored.instructions,
    instructions_packed: stored.instructions_packed,
    context: stored.context,
    context_packed: stored.context_packed,
    head: Some(head),
  )
}

fn store_prompt(
  kind: stored_prompt.Kind,
  prompt: PinnedPrompt,
) -> stored_prompt.StoredPrompt {
  stored_prompt.pack(
    kind,
    prompt.instructions,
    context_block.pack(prompt.context),
  )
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
  use rows <- result.try(conversation_sql.known_prompt(db:, session: id))
  case rows {
    [row] ->
      stored_prompt.StoredPrompt(
        instructions: row.instructions,
        instructions_packed: row.instructions_packed,
        context: row.context,
        context_packed: row.context_packed,
      )
      |> read_prompt
      |> result.map(option.map(_, fn(prompt) { #(prompt, row.tools) }))
    _ -> Ok(None)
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
  let stored = store_prompt(stored_prompt.Known, prompt)
  conversation_sql.remember_prompt(
    db:,
    id:,
    instructions: stored.instructions,
    instructions_packed: stored.instructions_packed,
    context: stored.context,
    context_packed: stored.context_packed,
    tools:,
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
