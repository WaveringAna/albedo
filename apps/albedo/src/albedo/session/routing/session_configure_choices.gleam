//// Strategy normalization and capability choice resolution for session
//// configuration changes.

import albedo/assembly/composition/capability_catalog
import albedo/assembly/composition/selection
import albedo/kernel/commands/base
import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/runtime/catalog as session_catalog
import albedo/session/session_state
import albedo_sdk/extension
import albedo_sdk/store
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result

@internal
pub fn normalize_strategies(
  candidate: config.Configuration,
  patch: option.Option(option.Option(dict.Dict(String, option.Option(Bool)))),
  installed: List(extension.Extension),
) -> Result(config.Configuration, Refusal) {
  let strategy = fn(name) {
    installed
    |> list.filter(fn(item) { item.name == name })
    |> extension.compaction
    != None
  }
  case patch {
    Some(Some(changes)) -> {
      let chosen =
        dict.to_list(changes)
        |> list.filter(fn(choice) {
          choice.1 == Some(True) && strategy(choice.0)
        })
      case chosen {
        [] -> Ok(candidate)
        [choice] ->
          Ok(drop_other_strategies(candidate, changes, choice.0, strategy))
        _ -> Error(refusal.SelectionConflict)
      }
    }
    _ -> Ok(candidate)
  }
}

fn drop_other_strategies(
  candidate: config.Configuration,
  changes: dict.Dict(String, option.Option(Bool)),
  chosen: String,
  strategy: fn(String) -> Bool,
) -> config.Configuration {
  let extensions =
    dict.fold(
      candidate.selection.extensions,
      candidate.selection.extensions,
      fn(choices, name, enabled) {
        case
          enabled
          && name != chosen
          && strategy(name)
          && !dict.has_key(changes, name)
        {
          True -> dict.delete(choices, name)
          False -> choices
        }
      },
    )
  config.Configuration(
    ..candidate,
    selection: config.Selection(..candidate.selection, extensions: extensions),
  )
}

@internal
pub fn resolve_choices(
  state: session_state.State(message),
  candidate: config.Configuration,
  patch: config.Patch,
) -> Result(List(config.Choice), Refusal) {
  use saved <- result.try(
    store.snapshot(runtime.ledger(state.host), config.choices_in(
      _,
      state.info.id,
    ))
    |> refusal.storage,
  )
  let selection = patch.selection
  case
    selection.extensions == None
    && selection.skills == None
    && selection.instructions == None
    && selection.mcp == None
  {
    True -> Ok(saved)
    False -> {
      use catalog <- result.try(
        session_catalog.inspect(
          state.home,
          session_catalog.Inventory(
            runtime.ledger(state.host),
            runtime.base(state.host),
            runtime.installed(state.host),
            runtime.quarantined(state.host),
            runtime.base_defaults(state.host),
            runtime.followers(state.host),
            runtime.peers(state.host),
          ),
          state.info.id,
        )
        |> result.map_error(session_catalog.refuse),
      )
      use _ <- result.try(
        case selection.skills != None || selection.instructions != None {
          True ->
            case patch.catalog_revision == Some(catalog.revision) {
              True -> Ok(Nil)
              False -> Error(refusal.CatalogChanged)
            }
          False -> Ok(Nil)
        },
      )
      use choices <- result.try(
        list.try_fold(
          [
            #("extensions", "extension", candidate.selection.extensions),
            #("skills", "skill", candidate.selection.skills),
            #("instructions", "instruction", candidate.selection.instructions),
            #("mcp", "mcp", candidate.selection.mcp),
          ],
          [],
          fn(choices, group) {
            // `python` was an extension in earlier releases; it is now the
            // harness base every session composes, so a choice naming it is
            // satisfied and recorded nowhere.
            let requested =
              dict.to_list(group.2)
              |> list.filter(fn(choice) {
                group.1 != "extension" || choice.0 != base.name
              })
            use resolved <- result.try(
              list.try_map(requested, resolve_candidate_choice(
                catalog.candidates,
                saved,
                group.0,
                group.1,
                _,
              )),
            )
            use resolved <- result.try(resolve_aliases(
              resolved,
              catalog.candidates,
            ))
            Ok(list.append(choices, resolved))
          },
        ),
      )
      let defaults =
        catalog.candidates
        |> list.filter(fn(row) {
          row.kind == capability_catalog.Extension
          && option.unwrap(row.global_preference, False)
        })
        |> list.map(fn(row) { row.id })
      use _ <- result.try(
        selection.select(
          runtime.installed(state.host),
          defaults,
          dict.to_list(candidate.selection.extensions),
        )
        |> selection.validate_selection
        |> result.replace_error(refusal.SelectionInvalid),
      )
      Ok(choices)
    }
  }
}

/// A discovered replacement owns its setting; an absent source cannot override it.
fn resolve_candidate_choice(
  candidates: List(session_catalog.Candidate),
  saved: List(config.Choice),
  group_kind: String,
  candidate_kind: String,
  choice: #(String, Bool),
) -> Result(config.Choice, Refusal) {
  case
    list.find(candidates, fn(row) {
      capability_catalog.kind_name(row.kind) == candidate_kind
      && row.id == choice.0
    })
  {
    Ok(row) -> {
      use _ <- result.try(
        case choice.1 && { !row.valid || row.shadowed_by != None } {
          True -> Error(refusal.CandidateUnavailable)
          False -> Ok(Nil)
        },
      )
      use key <- result.try(case row.preference_key, choice.1 {
        Some(key), _ -> Ok(key)
        None, False ->
          saved
          |> list.find(fn(previous) {
            previous.kind == group_kind && previous.candidate == choice.0
          })
          |> result.map(fn(previous) { previous.preference_key })
          |> result.replace_error(refusal.CandidateUnavailable)
        None, True -> Error(refusal.CandidateUnavailable)
      })
      Ok(config.Choice(group_kind, choice.0, key, choice.1))
    }
    Error(_) -> resolve_saved_choice(saved, group_kind, choice)
  }
}

fn resolve_saved_choice(
  saved: List(config.Choice),
  group_kind: String,
  choice: #(String, Bool),
) -> Result(config.Choice, Refusal) {
  saved
  |> list.find(fn(row) {
    row.kind == group_kind
    && row.candidate == choice.0
    && { !choice.1 || row.enabled }
  })
  |> result.map(fn(row) { config.Choice(..row, enabled: choice.1) })
  |> result.replace_error(refusal.CandidateUnavailable)
}

fn resolve_aliases(
  choices: List(config.Choice),
  candidates: List(session_catalog.Candidate),
) -> Result(List(config.Choice), Refusal) {
  let discovered = fn(choice: config.Choice) {
    list.any(candidates, fn(candidate) {
      candidate.id == choice.candidate
      && candidate.valid
      && candidate.preference_key == Some(choice.preference_key)
    })
  }
  use resolved <- result.try(
    list.try_fold(choices, dict.new(), fn(resolved, choice) {
      case dict.get(resolved, choice.preference_key) {
        Error(_) -> Ok(dict.insert(resolved, choice.preference_key, choice))
        Ok(previous) ->
          case discovered(previous), discovered(choice) {
            False, True ->
              Ok(dict.insert(resolved, choice.preference_key, choice))
            True, False -> Ok(resolved)
            _, _ -> Error(refusal.DuplicateCandidatePreference)
          }
      }
    }),
  )
  Ok(dict.values(resolved))
}
