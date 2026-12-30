//// Ordered core data upgrades after schema initialisation, before sessions start.

import albedo/records/storage/migrations/effort_names
import albedo/records/storage/migrations/image_store
import albedo/records/storage/migrations/pending_inputs_inbox
import albedo/records/storage/migrations/session_context_blocks
import albedo/records/storage/migrations/session_profiles
import albedo/records/storage/migrations/session_prompt_frames
import albedo/records/storage/migrations/session_prompts
import albedo/records/storage/migrations/session_titles
import albedo/records/storage/migrations/stats_hours
import albedo/records/storage/migrations/transcript_classes
import albedo/records/storage/migrations/transcript_kinds
import albedo/records/storage/migrations/usage_hours
import albedo/records/storage/transcript/transcript_payloads
import albedo/records/storage/transcript/transcript_text
import albedo_sdk/migration.{type Compatibility, Additive, Breaking}
import albedo_sdk/store
import gleam/list
import gleam/result

/// One core upgrade: its name, what a build without it makes of its result,
/// and its run, which takes the pre-upgrade backup path and returns the rows
/// it rewrote.
type Step {
  Step(
    name: String,
    compatibility: Compatibility,
    run: fn(store.Store, String) -> Result(Int, String),
  )
}

/// Every breaking migration whose declaration this build no longer carries:
/// a core step that was removed, or an extension migration, including one
/// whose whole extension was removed. A home may record them, so their names
/// stay known for good. This is the one list for every owner.
pub const retired: List(String) = ["transcript_payloads"]

/// Upgrade image storage, classify transcript rows and record their kinds,
/// note which profiles wrote each session's rows, move session prompts to
/// their own table and store their context as blocks, move waiting inputs
/// into the inbox, rename saved `extra-low` efforts to `minimal`, index
/// transcript text, then count what was done by the hour. Each step's
/// compatibility says why.
fn steps() -> List(Step) {
  [
    // Rows keep references to images moved out of them.
    Step("image_store", Breaking, image_store.run),
    // A new column, filled, and indexes over it.
    Step("transcript_classes", Additive, rowless(transcript_classes.run)),
    // A new column, filled; rows keep the text older builds read.
    Step("transcript_kinds", Additive, rowless(transcript_kinds.run)),
    // A new table, filled, kept by triggers on the rows every build writes.
    Step("session_profiles", Additive, rowless(session_profiles.run)),
    // The prompt columns leave `sessions` for a table of their own.
    Step("session_prompts", Breaking, rowless(session_prompts.run)),
    // Saved prompts' context is rewritten from rendered inputs to blocks.
    Step(
      "session_context_blocks",
      Breaking,
      rowless(session_context_blocks.run),
    ),
    // Older builds cannot read the compressed prompt columns.
    Step("session_prompt_frames", Breaking, session_prompt_frames.run),
    // A flag every build that has the column reads the same way.
    Step("session_titles", Additive, rowless(session_titles.run)),
    // A new table, filled, kept by a trigger on the rows every build writes.
    Step("usage_hours", Additive, rowless(usage_hours.run)),
    // Waiting inputs leave `pending_inputs`, and later ones never go there.
    Step("pending_inputs_inbox", Breaking, rowless(pending_inputs_inbox.run)),
    // Saved efforts are rewritten to a name older builds do not know.
    Step("effort_names", Breaking, rowless(effort_names.run)),
    // A new index, kept by triggers on the rows every build writes.
    Step("transcript_text", Additive, rowless(transcript_text.install)),
    // Rows can need a dictionary or share their stored bytes with a fork.
    Step("transcript_sharing", Breaking, fn(ledger, _backup) {
      transcript_payloads.run(ledger)
    }),
    // A new table, filled, kept by triggers on the rows every build writes.
    Step("stats_hours", Additive, rowless(stats_hours.run)),
  ]
}

fn rowless(
  run: fn(store.Store) -> Result(Nil, String),
) -> fn(store.Store, String) -> Result(Int, String) {
  fn(ledger, _backup) { run(ledger) |> result.replace(0) }
}

/// Runs every core step in order, recording each breaking one first, and
/// stops at the first failure. Returns the rows each step rewrote.
/// Extension upgrades follow via the runtime; this module knows only core
/// storage.
pub fn run(
  ledger: store.Store,
  backup: String,
) -> Result(List(#(String, Int)), String) {
  list.try_map(steps(), fn(step) {
    migration.apply(ledger, step.name, step.compatibility, fn() {
      step.run(ledger, backup)
    })
    |> result.map(fn(rows) { #(step.name, rows) })
  })
}

/// The name of every core step.
pub fn names() -> List(String) {
  list.map(steps(), fn(step) { step.name })
}

/// The name of every breaking core step.
pub fn breaking() -> List(String) {
  steps()
  |> list.filter(fn(step) { step.compatibility == Breaking })
  |> list.map(fn(step) { step.name })
}
