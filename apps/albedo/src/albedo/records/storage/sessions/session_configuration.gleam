//// Durable editable session state. Callers validate runtime policy before
//// committing a candidate on the shared store connection.

import albedo/generated/sql/assembly/composition/selection_sql
import albedo/generated/sql/records/storage/sessions/session_configuration_sql
import albedo/platform/refusal.{type Refusal}
import albedo/platform/settings/live_output
import albedo/records/storage/operations
import albedo/records/storage/sessions/family
import albedo/records/storage/sessions/session_prompts
import albedo_bytes/scalars
import albedo_clock
import albedo_model as types
import albedo_sdk/prompts
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sqlite
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Preferences {
  Preferences(pinned: Bool, pin_order: Option(Int), archived: Bool, opens: Int)
}

pub type Selection {
  Selection(
    extensions: Dict(String, Bool),
    skills: Dict(String, Bool),
    instructions: Dict(String, Bool),
    mcp: Dict(String, Bool),
  )
}

pub type Configuration {
  Configuration(
    id: String,
    name: Option(String),
    automatic_name: String,
    workspace: String,
    provider_profile: String,
    model: String,
    effort: Option(String),
    tier: Option(String),
    fast: Bool,
    cyber_access: Option(String),
    /// The window compaction measures against, instead of the model's.
    context_window: Option(Int),
    revision: Int,
    family: family.Facts,
    preferences: Preferences,
    selection: Selection,
    prompts: Option(prompts.Metadata),
    assistant_name: Option(String),
    /// The session's own live output mode; None follows the home's default.
    live_output: Option(live_output.Mode),
  )
}

pub type Version {
  Version(revision: Int, family_revision: Int)
}

pub type SelectionPatch {
  SelectionPatch(
    extensions: Option(Option(Dict(String, Option(Bool)))),
    skills: Option(Option(Dict(String, Option(Bool)))),
    instructions: Option(Option(Dict(String, Option(Bool)))),
    mcp: Option(Option(Dict(String, Option(Bool)))),
  )
}

pub type Patch {
  Patch(
    name: Option(Option(String)),
    provider_profile: Option(String),
    model: Option(String),
    effort: Option(Option(String)),
    tier: Option(Option(String)),
    fast: Option(Bool),
    cyber_access: Option(Option(String)),
    context_window: Option(Option(Int)),
    pinned: Option(Bool),
    archived: Option(Bool),
    /// Where the session sits among the pinned: before the named pinned
    /// session, or last for None.
    pin_before: Option(Option(String)),
    selection: SelectionPatch,
    catalog_revision: Option(String),
    prompts: Option(Option(prompts.PromptSet)),
    assistant_name: Option(Option(String)),
    live_output: Option(Option(live_output.Mode)),
  )
}

pub const no_edits =
  Patch(
    name: None,
    provider_profile: None,
    model: None,
    effort: None,
    tier: None,
    fast: None,
    cyber_access: None,
    context_window: None,
    pinned: None,
    archived: None,
    pin_before: None,
    selection: SelectionPatch(None, None, None, None),
    catalog_revision: None,
    prompts: None,
    assistant_name: None,
    live_output: None,
  )

pub type Visit {
  Visit(visit_id: String, session_id: String, opens: Int)
}

/// Catalog identity and the key runtime loaders use are captured together.
pub type Choice {
  Choice(kind: String, candidate: String, preference_key: String, enabled: Bool)
}

pub type Edit {
  Edit(
    expected: Version,
    candidate: Configuration,
    protocol: types.Protocol,
    choices: List(Choice),
    pin_before: Option(Option(String)),
    append: fn(sqlight.Connection) -> Result(Option(transcript.Entry), String),
  )
}

pub fn display_name(value: Configuration) -> String {
  case value.name, value.family.member {
    Some(name), _ -> name
    None, Some(member) -> member.name
    None, None -> value.automatic_name
  }
  |> clean_name
  |> option.unwrap("")
}

/// Human session names are one display-safe line. Their creation intent remains
/// exact; names replace controls and invisibles, fold whitespace, and contain
/// at most 4096 Unicode scalars even when one grapheme contains many marks.
pub fn clean_name(name: String) -> Option(String) {
  let masked =
    bit_array.to_string(mask_name_controls(<<name:utf8>>, <<>>))
    |> result.unwrap("")
  let clean =
    masked
    |> string.trim
    |> string.split(" ")
    |> list.filter(fn(part) { part != "" })
    |> string.join(" ")
    |> scalars.take(4096)
    |> string.trim
  case clean {
    "" -> None
    _ -> Some(clean)
  }
}

pub fn apply(current: Configuration, patch: Patch) -> Configuration {
  let name = option.unwrap(patch.name, current.name)
  let name = option.then(name, clean_name)
  let preferences =
    Preferences(
      ..current.preferences,
      pinned: option.unwrap(patch.pinned, current.preferences.pinned),
      archived: option.unwrap(patch.archived, current.preferences.archived),
    )
  Configuration(
    ..current,
    name: name,
    provider_profile: option.unwrap(
      patch.provider_profile,
      current.provider_profile,
    ),
    model: option.unwrap(patch.model, current.model),
    effort: option.unwrap(patch.effort, current.effort),
    tier: chosen_tier(option.unwrap(patch.tier, current.tier)),
    fast: option.unwrap(patch.fast, current.fast),
    cyber_access: option.unwrap(patch.cyber_access, current.cyber_access),
    context_window: option.unwrap(patch.context_window, current.context_window),
    preferences: preferences,
    prompts: case patch.prompts {
      None -> current.prompts
      Some(None) -> None
      Some(Some(value)) -> Some(prompts.metadata(value))
    },
    assistant_name: option.unwrap(patch.assistant_name, current.assistant_name),
    live_output: option.unwrap(patch.live_output, current.live_output),
    selection: Selection(
      apply_choices(current.selection.extensions, patch.selection.extensions),
      apply_choices(current.selection.skills, patch.selection.skills),
      apply_choices(
        current.selection.instructions,
        patch.selection.instructions,
      ),
      apply_choices(current.selection.mcp, patch.selection.mcp),
    ),
  )
}

/// reserved ids: each clears the chosen tier
pub fn chosen_tier(tier: Option(String)) -> Option(String) {
  case tier {
    Some(id) ->
      case string.trim(id) {
        "" | "default" | "reset" | "off" -> None
        id -> Some(id)
      }
    None -> None
  }
}

fn apply_choices(
  current: Dict(String, Bool),
  patch: Option(Option(Dict(String, Option(Bool)))),
) -> Dict(String, Bool) {
  case patch {
    None -> current
    Some(None) -> dict.new()
    Some(Some(changes)) ->
      dict.fold(changes, current, fn(choices, key, choice) {
        case choice {
          Some(enabled) -> dict.insert(choices, key, enabled)
          None -> dict.delete(choices, key)
        }
      })
  }
}

pub fn choices_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(Choice), String) {
  session_configuration_sql.choices_in(db:, session:)
  |> result.map(
    list.map(_, fn(row) {
      Choice(row.kind, row.candidate, row.preference_key, row.enabled != 0)
    }),
  )
}

pub fn store_selection_in(
  db: sqlight.Connection,
  session: String,
  choice: Choice,
) -> Result(Nil, String) {
  session_configuration_sql.insert_selection_choice(
    db: db,
    session: session,
    kind: choice.kind,
    candidate: choice.candidate,
    preference_key: choice.preference_key,
    enabled: case choice.enabled {
      True -> 1
      False -> 0
    },
  )
}

/// Runtime validation precedes this call. Recheck the captured validators
/// inside the transaction so a concurrent family change cannot authorize it.
/// Returns the saved session and the other sessions whose pin number changed.
pub fn commit_in(
  db: sqlight.Connection,
  edit: Edit,
) -> Result(#(Configuration, List(String), Option(transcript.Entry)), Refusal) {
  store.transaction_with(db, refusal.Unavailable, fn() {
    commit_edit_in(db, edit)
  })
}

fn commit_edit_in(
  db: sqlight.Connection,
  edit: Edit,
) -> Result(#(Configuration, List(String), Option(transcript.Entry)), Refusal) {
  let candidate = edit.candidate
  use _ <- result.try(family.open_in(db, candidate.id))
  use current <- result.try({ read_in(db, candidate.id) |> refusal.storage })
  use <- bool.guard(
    when: current.revision != edit.expected.revision
      || current.family.revision != edit.expected.family_revision,
    return: Error(refusal.ConfigurationChanged),
  )
  use _ <- result.try({
    session_configuration_sql.commit_in(
      db: db,
      param: current.provider_profile,
      session: candidate.id,
      param_2: current.provider_profile,
    )
    |> refusal.storage
  })
  let pinned = candidate.preferences.pinned
  use pin_order <- result.try(next_pin_order_in(db, current, pinned))
  use _ <- result.try(save_configuration_in(
    db,
    candidate,
    edit.protocol,
    pinned,
    pin_order,
  ))
  use note <- result.try({ edit.append(db) |> refusal.storage })
  use renumbered <- result.try(move_pin(
    db,
    candidate.id,
    pinned,
    edit.pin_before,
  ))
  use _ <- result.try(replace_selection_choices_in(
    db,
    candidate.id,
    current.selection.extensions,
    edit.choices,
  ))
  { read_in(db, candidate.id) |> refusal.storage }
  |> result.map(fn(saved) { #(saved, renumbered, note) })
}

fn next_pin_order_in(
  db: sqlight.Connection,
  current: Configuration,
  pinned: Bool,
) -> Result(Option(Int), Refusal) {
  case pinned, current.preferences.pinned {
    False, _ -> Ok(None)
    True, True -> Ok(current.preferences.pin_order)
    True, False ->
      session_configuration_sql.next_pin_order(db: db)
      |> albedo_sqlite.first(missing: "pin order unavailable")
      |> refusal.storage
      |> result.map(Some)
  }
}

fn save_configuration_in(
  db: sqlight.Connection,
  candidate: Configuration,
  protocol: types.Protocol,
  pinned: Bool,
  pin_order: Option(Int),
) -> Result(Nil, Refusal) {
  session_configuration_sql.save_configuration(
    db: db,
    name: candidate.name,
    provider: Some(candidate.provider_profile),
    model: candidate.model,
    protocol: types.protocol_name(protocol),
    effort: candidate.effort,
    tier: candidate.tier,
    fast: bool_int(candidate.fast),
    cyber_access: candidate.cyber_access,
    context_window: candidate.context_window,
    live_output: option.map(candidate.live_output, live_output.name),
    pinned: bool_int(pinned),
    pin_order: pin_order,
    archived: bool_int(candidate.preferences.archived),
    session: candidate.id,
  )
  |> refusal.storage
}

fn bool_int(flag: Bool) -> Int {
  use <- bool.guard(when: flag, return: 1)
  0
}

fn replace_selection_choices_in(
  db: sqlight.Connection,
  session: String,
  previous_extensions: Dict(String, Bool),
  choices: List(Choice),
) -> Result(Nil, Refusal) {
  use _ <- result.try({
    session_configuration_sql.clear_selection_choices(db: db, session: session)
    |> refusal.storage
  })
  use _ <- result.try({
    previous_extensions
    |> dict.keys
    |> list.filter(fn(name) {
      !list.any(choices, fn(choice) {
        choice.kind == "extensions" && choice.candidate == name
      })
    })
    |> list.try_each(fn(name) {
      selection_sql.record(db: db, session: session, name: name)
    })
    |> refusal.storage
  })
  list.try_each(choices, fn(choice) {
    case choice.kind {
      "extensions" ->
        selection_sql.set_extension_enabled(
          db: db,
          session: session,
          name: choice.candidate,
          enabled: bool_int(choice.enabled),
        )
      _ -> store_selection_in(db, session, choice)
    }
    |> refusal.storage
  })
}

fn split_pin_target(
  others: List(#(String, Int)),
  target: Option(String),
) -> Result(#(List(#(String, Int)), List(#(String, Int))), Refusal) {
  case target {
    None -> Ok(#(others, []))
    Some(target) ->
      case list.split_while(others, fn(pin) { pin.0 != target }) {
        #(_, []) -> Error(refusal.PinTargetInvalid)
        split -> Ok(split)
      }
  }
}

/// Puts a pinned session before another pinned one, or last. Only the pins
/// whose number must change are written: the moved one alone when a free
/// number lies between its new neighbours, else the fewest neighbours shifted
/// toward a free number. Returns the other sessions it renumbered, for the
/// caller to announce. Their configuration revision stays: a pin number is
/// never written from what a client read, so it cannot conflict with an edit.
fn move_pin(
  db: sqlight.Connection,
  id: String,
  pinned: Bool,
  before: Option(Option(String)),
) -> Result(List(String), Refusal) {
  case before, pinned {
    None, _ -> Ok([])
    Some(_), False -> Error(refusal.PinMoveUnpinned)
    Some(target), True -> {
      use pins <- result.try({
        session_configuration_sql.move_pin(db: db)
        |> result.map(
          list.map(_, fn(row) {
            let pin = row.pin
            let order = row.row_order
            #(pin, order)
          }),
        )
        |> refusal.storage
      })
      let #(moved, others) = list.partition(pins, fn(pin) { pin.0 == id })
      let current = case moved {
        [#(_, order), ..] -> order
        [] -> -1
      }
      use #(earlier, later) <- result.try(split_pin_target(others, target))
      let changed = place(id, current, list.reverse(earlier), later)
      use _ <- result.try(
        list.try_each(changed, fn(entry) {
          {
            session_configuration_sql.set_pin_order(
              db: db,
              pin_order: Some(entry.1),
              id: entry.0,
            )
            |> refusal.storage
          }
        }),
      )
      Ok(
        list.filter_map(changed, fn(entry) {
          case entry.0 == id {
            True -> Error(Nil)
            False -> Ok(entry.0)
          }
        }),
      )
    }
  }
}

/// The new numbers when `id`, numbered `current`, goes after `before` (nearest
/// first) and ahead of `after`. Pin numbers are never negative.
pub fn place(
  id: String,
  current: Int,
  before: List(#(String, Int)),
  after: List(#(String, Int)),
) -> List(#(String, Int)) {
  let low = case before {
    [#(_, order), ..] -> order + 1
    [] -> 0
  }
  case after {
    [] if current >= low -> []
    [] -> [#(id, low)]
    [#(_, next), ..] if current >= low && current < next -> []
    [#(_, next), ..] if low < next -> [#(id, { low + next - 1 } / 2)]
    [#(_, next), ..] -> shift_around(id, low, next, before, after)
  }
}

fn shift_around(
  id: String,
  low: Int,
  next: Int,
  before: List(#(String, Int)),
  after: List(#(String, Int)),
) -> List(#(String, Int)) {
  let up = shift_up(after, low, [#(id, low)])
  let down = case next > 0 {
    True -> shift_down(before, next - 1, [#(id, next - 1)])
    False -> Error(Nil)
  }
  case down {
    Ok(down) ->
      case list.length(down) < list.length(up) {
        True -> down
        False -> up
      }
    Error(Nil) -> up
  }
}

/// Numbers the pins above `previous` until one already is.
fn shift_up(
  pins: List(#(String, Int)),
  previous: Int,
  shifted: List(#(String, Int)),
) -> List(#(String, Int)) {
  case pins {
    [#(pin, order), ..rest] if order <= previous ->
      shift_up(rest, previous + 1, [#(pin, previous + 1), ..shifted])
    _ -> shifted
  }
}

/// Numbers the pins, nearest first, below `next` until one already is; an
/// error when that would go below 0.
fn shift_down(
  pins: List(#(String, Int)),
  next: Int,
  shifted: List(#(String, Int)),
) -> Result(List(#(String, Int)), Nil) {
  case pins {
    [#(_, order), ..] if order >= next && next == 0 -> Error(Nil)
    [#(pin, order), ..rest] if order >= next ->
      shift_down(rest, next - 1, [#(pin, next - 1), ..shifted])
    _ -> Ok(shifted)
  }
}

pub fn initialise_in(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(session_configuration_sql.upgrade_sessions(db:))
  session_configuration_sql.create_configuration_tables(db: db)
}

fn selection_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Selection, String) {
  use rows <- result.try(session_configuration_sql.selection_in(
    db:,
    session: id,
  ))
  // UNION ALL emits the legacy rows last, so they still win on a shared key.
  Ok(
    list.fold(rows, empty_selection(), fn(selection, row) {
      choose(selection, row.kind, row.candidate, row.enabled != 0)
    }),
  )
}

/// A selection with no recorded choices.
pub fn empty_selection() -> Selection {
  Selection(dict.new(), dict.new(), dict.new(), dict.new())
}

/// `selection` with one stored choice applied; a later choice for the same
/// candidate wins. An unknown kind changes nothing.
pub fn choose(
  selection: Selection,
  kind: String,
  candidate: String,
  enabled: Bool,
) -> Selection {
  case kind {
    "extensions" ->
      Selection(
        ..selection,
        extensions: dict.insert(selection.extensions, candidate, enabled),
      )
    "skills" ->
      Selection(
        ..selection,
        skills: dict.insert(selection.skills, candidate, enabled),
      )
    "instructions" ->
      Selection(
        ..selection,
        instructions: dict.insert(selection.instructions, candidate, enabled),
      )
    "mcp" ->
      Selection(
        ..selection,
        mcp: dict.insert(selection.mcp, candidate, enabled),
      )
    _ -> selection
  }
}

pub fn read_in(
  db: sqlight.Connection,
  id: String,
) -> Result(Configuration, String) {
  use family <- result.try(family.capture_in(db, id))
  use selection <- result.try(selection_in(db, id))
  use prompt_metadata <- result.try(session_prompts.read_metadata_record_in(
    db,
    id,
  ))
  let selected_prompts =
    option.then(prompt_metadata, fn(value) { value.prompts })
  let assistant_name =
    option.then(prompt_metadata, fn(value) { value.assistant_name })
  session_configuration_sql.read_in(db: db, id: id)
  |> result.map(
    list.map(_, fn(row) {
      let name = row.name
      let automatic_name = row.automatic_name
      let workspace = row.workspace
      let provider = row.provider
      let model = row.model
      let effort = row.effort
      let tier = row.tier
      let revision = row.revision
      let pinned = row.pinned != 0
      let pin_order = row.pin_order
      let archived = row.archived != 0
      let opens = row.opens
      let context_window = row.context_window
      let fast = row.fast != 0
      let cyber_access = row.cyber_access
      let chosen_output = live_output.chosen(row.live_output)
      Configuration(
        id,
        option.then(name, clean_name),
        clean_name(automatic_name) |> option.unwrap(""),
        workspace,
        provider,
        model,
        effort,
        tier,
        fast,
        cyber_access,
        context_window,
        revision,
        family,
        Preferences(pinned, pin_order, archived, opens),
        selection,
        selected_prompts,
        assistant_name,
        chosen_output,
      )
    }),
  )
  |> albedo_sqlite.first(missing: "session not found")
}

/// The session's own live output mode, None when it follows the default.
pub fn live_output(
  ledger: store.Store,
  id: String,
) -> Result(Option(live_output.Mode), String) {
  store.reading(ledger, fn(connection) {
    session_configuration_sql.live_output(db: connection, id: id)
  })
  |> result.map(fn(rows) {
    list.first(rows)
    |> option.from_result
    |> option.flatten
    |> live_output.chosen
  })
}

/// Records the window a new session compacts against.
pub fn save_context_window_in(
  db: sqlight.Connection,
  id: String,
  window: Option(Int),
) -> Result(Nil, String) {
  case window {
    None -> Ok(Nil)
    Some(tokens) ->
      session_configuration_sql.save_context_window_in(
        db: db,
        context_window: Some(tokens),
        id: id,
      )
  }
}

/// The window this session compacts against, when one was set for it.
pub fn context_window(
  ledger: store.Store,
  id: String,
) -> Result(Option(Int), String) {
  store.reading(ledger, fn(connection) {
    session_configuration_sql.context_window(db: connection, id: id)
  })
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.flatten
  })
}

/// A known visit returns its original count, even after subsequent visits or
/// session deletion. New identities increment and record together. A new
/// identity for a session that does not exist is `SessionNotFound`.
pub fn visit(
  ledger: store.Store,
  session_id: String,
  visit_id: String,
) -> Result(#(Visit, Bool), Refusal) {
  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      record_visit_in(db, session_id, visit_id)
    })
  })
}

fn record_visit_in(
  db: sqlight.Connection,
  session_id: String,
  visit_id: String,
) -> Result(#(Visit, Bool), Refusal) {
  use known <- result.try({
    session_configuration_sql.visit(db: db, id: visit_id)
    |> result.map(
      list.map(_, fn(row) {
        let session = row.session_id
        let opens = row.opens
        Visit(visit_id, session, opens)
      }),
    )
    |> refusal.storage
  })
  case known {
    [visit, ..] ->
      case visit.session_id == session_id {
        True -> Ok(#(visit, False))
        False -> Error(refusal.IdConflict)
      }
    [] -> {
      let now = albedo_clock.system_ms()
      use _ <- result.try(operations.validate_id(visit_id, now))
      use counts <- result.try({
        session_configuration_sql.increment_open_count(db: db, id: session_id)
        |> refusal.storage
      })
      // A missing session is final, not a store that may answer later.
      use count <- result.try(case counts {
        [count, ..] -> Ok(count)
        [] -> Error(refusal.SessionNotFound)
      })
      use _ <- result.try({
        session_configuration_sql.record_visit_receipt(
          db: db,
          id: Some(visit_id),
          session_id: session_id,
          opens: count,
          created_at: now,
        )
        |> refusal.storage
      })
      use _ <- result.try({
        session_configuration_sql.prune_visit_receipts(
          db: db,
          created_at: now - operations.retention_ms,
        )
        |> refusal.storage
      })
      Ok(#(Visit(visit_id, session_id, count), True))
    }
  }
}

fn mask_name_controls(bytes: BitArray, masked: BitArray) -> BitArray {
  case bytes {
    <<codepoint:utf8_codepoint, rest:bytes>> ->
      case is_masked_name_codepoint(string.utf_codepoint_to_int(codepoint)) {
        True -> mask_name_controls(rest, <<masked:bits, 32>>)
        False ->
          mask_name_controls(rest, <<masked:bits, codepoint:utf8_codepoint>>)
      }
    _ -> masked
  }
}

fn is_masked_name_codepoint(value: Int) -> Bool {
  is_ascii_or_latin_control(value) || is_unicode_format_control(value)
}

fn is_ascii_or_latin_control(value: Int) -> Bool {
  value <= 31 || { value >= 127 && value <= 159 } || value == 173
}

fn is_unicode_format_control(value: Int) -> Bool {
  value == 8203
  || { value >= 8206 && value <= 8207 }
  || { value >= 8232 && value <= 8238 }
  || { value >= 8288 && value <= 8297 }
  || value == 65_279
}
