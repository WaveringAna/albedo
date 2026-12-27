//// The model, effort and tier change a session makes at its next request.

import albedo/generated/sql/records/history/conversation_sql
import albedo_sdk/store
import albedo_sqlite
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Who asked for a queued change: the person, or the session of an agent.
pub type Asker {
  Person
  Agent(session: String)
}

pub type Asked(value) {
  Asked(by: Asker, value: value)
}

/// What changes at a session's next request. A field nobody asked for stays
/// as the session has it then.
pub type PendingSwitch {
  PendingSwitch(
    /// The profile and the model.
    model: Option(Asked(#(String, String))),
    effort: Option(Asked(Option(String))),
    tier: Option(Asked(Option(String))),
  )
}

pub const no_switch = PendingSwitch(None, None, None)

/// Returns the change queued for `id`, if one is stored.
pub fn pending_switch(
  store: store.Store,
  id: String,
) -> Result(Option(PendingSwitch), String) {
  store.reading(store, fn(connection) {
    conversation_sql.pending_switch(db: connection, id: id)
    |> result.map(
      list.map(_, fn(row) {
        PendingSwitch(
          model: case row.provider, row.model {
            Some(provider), Some(model) -> asked(row.caller, #(provider, model))
            _, _ -> None
          },
          effort: asked(row.effort_caller, row.effort),
          tier: asked(row.tier_caller, row.tier),
        )
      }),
    )
  })
  |> albedo_sqlite.optional_first
}

fn asked(caller: Option(String), value: value) -> Option(Asked(value)) {
  option.map(caller, fn(caller) {
    case caller {
      "person" -> Asked(Person, value)
      session -> Asked(Agent(session), value)
    }
  })
}

fn caller(asked: Option(Asked(value))) -> Option(String) {
  option.map(asked, fn(asked) {
    case asked.by {
      Person -> "person"
      Agent(session) -> session
    }
  })
}

/// Stores the change queued for `id`, replacing the one before it.
pub fn save_pending_switch(
  store: store.Store,
  id: String,
  pending: PendingSwitch,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.save_pending_switch(
    db: _,
    pending_switch_caller: caller(pending.model),
    pending_switch_provider: option.map(pending.model, fn(model) {
      model.value.0
    }),
    pending_switch_model: option.map(pending.model, fn(model) { model.value.1 }),
    pending_switch_effort_caller: caller(pending.effort),
    pending_switch_effort: option.then(pending.effort, fn(effort) {
      effort.value
    }),
    pending_switch_tier_caller: caller(pending.tier),
    pending_switch_tier: option.then(pending.tier, fn(tier) { tier.value }),
    id: id,
  ))
}

/// Clears the change queued for `id`.
pub fn clear_pending_switch(
  store: store.Store,
  id: String,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.clear_pending_switch(db: _, id: id))
}
