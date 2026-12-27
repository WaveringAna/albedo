//// A session's saved extension selection: which extensions it runs over the
//// installed set and the global defaults, how a change is proposed, checked
//// and recorded, the raised context caps and saved compact-at windows, and
//// the summaries the UI shows.

import albedo/assembly/composition/composition
import albedo/generated/sql/assembly/composition/selection_sql
import albedo/kernel/commands/base
import albedo/platform/refusal
import albedo/records/storage/sessions/family
import albedo/workspace/worktree
import albedo_protect
import albedo_sdk/context_limits
import albedo_sdk/extension
import albedo_sdk/extension/grants
import albedo_sdk/page
import albedo_sdk/selection as sdk_selection
import albedo_sdk/settings
import albedo_sdk/settings_store
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type SelectionError {
  ConflictingStrategies
  InvalidSelection(String)
}

/// Validate global defaults before publication. One newly chosen strategy
/// replaces earlier explicit choices; an incoming null still means inheritance.
/// A choice naming the harness base (`python`, an extension in earlier
/// releases) is accepted and changes nothing: the base is in every session.
pub fn change_defaults(
  installed: List(extension.Extension),
  built_in: List(String),
  current: List(#(String, Bool)),
  changes: List(#(String, Option(Bool))),
) -> Result(List(#(String, Bool)), SelectionError) {
  let strategies =
    list.filter(changes, fn(change) {
      change.1 == Some(True) && compaction_named(installed, change.0)
    })
  use _ <- result.try(case strategies {
    [] | [_] -> Ok(Nil)
    _ -> Error(ConflictingStrategies)
  })
  use _ <- result.try(
    list.try_each(changes, fn(change) {
      case
        change.1 == Some(True)
        && change.0 != base.name
        && !list.any(installed, fn(item) { item.name == change.0 })
      {
        True ->
          Error(InvalidSelection("extension is not installed: " <> change.0))
        False -> Ok(Nil)
      }
    }),
  )
  let choices =
    list.fold(changes, dict.from_list(current), fn(choices, change) {
      case change.1 {
        None -> dict.delete(choices, change.0)
        Some(enabled) -> dict.insert(choices, change.0, enabled)
      }
    })
  let choices =
    remove_replaced_strategies(choices, strategies, installed, changes)
  let choices = dict.to_list(choices)
  use _ <- result.try(
    validate_selection(select(installed, built_in, choices))
    |> result.map_error(InvalidSelection),
  )
  Ok(choices)
}

fn remove_replaced_strategies(
  choices: dict.Dict(String, Bool),
  strategies: List(#(String, Option(Bool))),
  installed: List(extension.Extension),
  changes: List(#(String, Option(Bool))),
) -> dict.Dict(String, Bool) {
  case strategies {
    [chosen] ->
      dict.fold(choices, choices, fn(choices, name, enabled) {
        case
          enabled
          && name != chosen.0
          && compaction_named(installed, name)
          && !list.any(changes, fn(change) { change.0 == name })
        {
          True -> dict.delete(choices, name)
          False -> choices
        }
      })
    _ -> choices
  }
}

/// At most one compaction strategy runs: when several are enabled and one of
/// them is explicitly chosen, the others are dropped.
fn exclusive(
  items: List(a),
  strategy: fn(a) -> Bool,
  chosen: fn(a) -> Bool,
) -> List(a) {
  let strategies = list.filter(items, strategy)
  case list.length(strategies) > 1 && list.any(strategies, chosen) {
    True -> list.filter(items, fn(item) { !strategy(item) || chosen(item) })
    False -> items
  }
}

/// The built-in defaults with the user's global choices from the `enabled`
/// section of extensions.json applied. An unreadable file keeps the built-in
/// defaults so a bad edit cannot make every session fail to open.
fn global_defaults(
  built_in: List(String),
  chosen: dict.Dict(String, Bool),
) -> List(String) {
  let kept =
    list.filter(built_in, fn(name) { dict.get(chosen, name) != Ok(False) })
  let added =
    true_keys(chosen) |> list.filter(fn(name) { !list.contains(kept, name) })
  list.append(kept, added)
}

fn global_choices() -> dict.Dict(String, Bool) {
  bool_section("enabled")
}

/// One boolean section of extensions.json, empty when it cannot be read.
fn bool_section(section: String) -> dict.Dict(String, Bool) {
  settings.load(section, decode.dict(decode.string, decode.bool), dict.new())
  |> result.unwrap(dict.new())
}

/// The keys a boolean section sets to true.
fn true_keys(section: dict.Dict(String, Bool)) -> List(String) {
  section
  |> dict.to_list
  |> list.filter_map(fn(pair) {
    case pair.1 {
      True -> Ok(pair.0)
      False -> Error(Nil)
    }
  })
}

/// The global defaults with one compaction strategy: a strategy the user
/// enabled by name displaces a built-in default one, so installing a new
/// default strategy cannot break an older explicit choice.
pub fn resolved_defaults(
  installed: List(extension.Extension),
  built_in: List(String),
) -> List(String) {
  defaults_with(installed, built_in, global_choices())
}

/// `resolved_defaults` with the global choices, the `enabled` section of
/// extensions.json, passed in.
pub fn defaults_with(
  installed: List(extension.Extension),
  built_in: List(String),
  chosen: dict.Dict(String, Bool),
) -> List(String) {
  defaults_among(compaction_names(installed), built_in, chosen)
}

/// `defaults_with` with the installed compaction strategies named.
fn defaults_among(
  strategies: List(String),
  built_in: List(String),
  chosen: dict.Dict(String, Bool),
) -> List(String) {
  exclusive(
    global_defaults(built_in, chosen),
    list.contains(strategies, _),
    fn(name) { dict.get(chosen, name) == Ok(True) },
  )
}

fn compaction_names(installed: List(extension.Extension)) -> List(String) {
  list.filter_map(installed, fn(ext) {
    case is_compaction(ext) {
      True -> Ok(ext.name)
      False -> Error(Nil)
    }
  })
}

/// Whether an extension runs for sessions with no override of their own,
/// resolved live against the saved `extensions.json` defaults.
fn enabled_by_default(
  installed: List(extension.Extension),
  default_enabled: List(String),
) -> fn(String) -> Bool {
  let strategies = compaction_names(installed)
  fn(name) {
    list.contains(
      defaults_among(strategies, default_enabled, global_choices()),
      name,
    )
  }
}

/// The `selection` capability (`sdk/selection`) over `installed` and the
/// built-in `default_enabled`. Its callbacks capture only the names they
/// need, since the host copies it into every composition.
pub fn capability(
  installed: List(extension.Extension),
  default_enabled: List(String),
) -> sdk_selection.Selection {
  sdk_selection.Selection(
    enabled_by_default: enabled_by_default(installed, default_enabled),
    session_allows: fn(db, session, name) {
      case overrides(db, session) {
        Ok(choices) -> !list.contains(choices, #(name, False))
        Error(_) -> False
      }
    },
    raised_caps:,
    raise_cap:,
  )
}

/// Models whose context cap the user raised, from the `raisedCaps` section
/// of extensions.json. An unreadable file raises nothing.
pub fn raised_caps() -> List(String) {
  true_keys(bool_section("raisedCaps"))
}

/// Raises or restores a model's context cap for every session.
pub fn raise_cap(model: String, raised: Bool) -> Result(Nil, String) {
  save_choices("raisedCaps", [
    #(model, case raised {
      True -> Some(True)
      False -> None
    }),
  ])
}

/// The window the user saved for a model to compact against, from the
/// `compactAt` section of extensions.json. An unreadable file, or an entry
/// that is no window the daemon accepts, saves nothing.
pub fn compact_at(model: String) -> Option(Int) {
  settings.load("compactAt", decode.dict(decode.string, decode.int), dict.new())
  |> result.unwrap(dict.new())
  |> dict.get(model)
  |> option.from_result
  |> option.then(fn(tokens) {
    case context_limits.is_window(tokens) {
      True -> Some(tokens)
      False -> None
    }
  })
}

/// The model's window before any saved compact-at: the provider's maximum
/// once the user raised the cap, its default window otherwise.
pub fn raised_window(info: extension.ModelInfo) -> Option(Int) {
  case info.max_context_tokens, list.contains(raised_caps(), info.model) {
    Some(max), True -> Some(max)
    _, _ -> info.context_tokens
  }
}

/// The window a session on this model gets: its saved compact-at when that
/// is below the model's window, the model's window otherwise.
pub fn window(model: String, info: Option(extension.ModelInfo)) -> Option(Int) {
  case compact_at(model), option.then(info, raised_window) {
    Some(saved), Some(model) -> Some(int.min(saved, model))
    Some(saved), None -> Some(saved)
    None, model -> model
  }
}

/// How a user changes which extensions a session runs. `SetSession` records a
/// choice for one session; `SetGlobal` changes the default every session
/// without its own choice follows; `Inherit` drops the session's choice.
pub type Change {
  SetSession(name: String, enabled: Bool)
  SetGlobal(name: String, enabled: Bool)
  Inherit(name: String)
}

pub fn change_name(change: Change) -> String {
  case change {
    SetSession(name, _) | SetGlobal(name, _) | Inherit(name) -> name
  }
}

/// Validate the selection a session would run after `change`, without writes.
/// The caller records desired intent before applying it. A global change must
/// also leave sessions without their own choices with a valid selection.
pub fn propose(
  ledger: store.Store,
  installed: List(extension.Extension),
  default_enabled: List(String),
  session: String,
  change: Change,
) -> Result(List(extension.Extension), String) {
  let name = change_name(change)
  use _ <- result.try(
    extension.named(installed, name)
    |> result.replace_error("unknown extension: " <> name),
  )
  use current <- result.try(overrides(storage.host(ledger), session))
  let defaults = resolved_defaults(installed, default_enabled)
  use _ <- result.try(validate_strategy_change(
    change,
    installed,
    defaults,
    current,
  ))
  let #(defaults, current) =
    proposed_choices(change, name, installed, defaults, current)
  use _ <- result.try(case change {
    SetGlobal(..) ->
      validate_selection(select(installed, defaults, []))
      |> result.map_error(fn(error) { "as the global default: " <> error })
    _ -> Ok(Nil)
  })
  let selected = select(installed, defaults, current)
  use _ <- result.try(validate_selection(selected))
  Ok(selected)
}

fn validate_strategy_change(
  change: Change,
  installed: List(extension.Extension),
  defaults: List(String),
  current: List(#(String, Bool)),
) -> Result(Nil, String) {
  case change {
    SetSession(name, False) ->
      case
        compaction_named(installed, name)
        && list.any(select(installed, defaults, current), fn(active) {
          active.name == name
        })
      {
        True -> Error("select another compaction strategy to replace " <> name)
        False -> Ok(Nil)
      }
    _ -> Ok(Nil)
  }
}

fn proposed_choices(
  change: Change,
  name: String,
  installed: List(extension.Extension),
  defaults: List(String),
  current: List(#(String, Bool)),
) -> #(List(String), List(#(String, Bool))) {
  let switching = case change {
    SetSession(_, True) | SetGlobal(_, True) ->
      compaction_named(installed, name)
    _ -> False
  }
  let survives = fn(other: String) -> Bool {
    other != name && { !switching || !compaction_named(installed, other) }
  }
  let #(defaults, current) = case change {
    SetSession(name, value) -> #(defaults, [
      #(name, value),
      ..list.filter(current, fn(pair) { survives(pair.0) })
    ])
    Inherit(name) -> #(
      defaults,
      list.filter(current, fn(pair) { pair.0 != name }),
    )
    SetGlobal(name, True) -> #(
      [name, ..list.filter(defaults, survives)],
      current,
    )
    SetGlobal(name, False) -> #(
      list.filter(defaults, fn(other) { other != name }),
      current,
    )
  }
  let current = case switching, change {
    True, SetSession(..) ->
      list.append(
        current,
        list.filter_map(installed, fn(ext) {
          case is_compaction(ext) && ext.name != name {
            True -> Ok(#(ext.name, False))
            False -> Error(Nil)
          }
        }),
      )
    _, _ -> current
  }
  #(defaults, current)
}

/// Whether another override or default keeps its place beside a compaction
/// switch: sibling strategies are displaced, everything else stays.
/// Persists a change `propose` accepted.
pub fn record(
  ledger: store.Store,
  session: String,
  change: Change,
  installed: List(extension.Extension),
  built_in: List(String),
) -> Result(Nil, String) {
  case change {
    SetSession(name, value) -> set_enabled(ledger, session, name, value)
    SetGlobal(name, value) ->
      save_defaults(ledger, installed, built_in, [#(name, value)])
    Inherit(name) ->
      store.writing(ledger, selection_sql.record(
        db: _,
        session: session,
        name: name,
      ))
  }
}

fn is_compaction(ext: extension.Extension) -> Bool {
  list.any(ext.plugins, fn(plugin) {
    case plugin {
      extension.CompactionPlugin(_) -> True
      _ -> False
    }
  })
}

/// Whether `name` names a compaction strategy extension. First match is the
/// only match: `validate_registry` rejects duplicate names.
fn compaction_named(
  installed: List(extension.Extension),
  name: String,
) -> Bool {
  case extension.named(installed, name) {
    Ok(ext) -> is_compaction(ext)
    Error(_) -> False
  }
}

fn set_enabled(
  ledger: store.Store,
  session: String,
  name: String,
  value: Bool,
) -> Result(Nil, String) {
  write_changes(ledger, session, [#(name, value)])
}

/// Persist a strategy replacement and the explicit choice in one transaction.
pub fn record_selected(
  ledger: store.Store,
  session: String,
  change: Change,
  previous: List(extension.Extension),
  selected: List(extension.Extension),
  installed: List(extension.Extension),
  built_in: List(String),
) -> Result(Nil, String) {
  let name = change_name(change)
  let replacing = case change {
    SetSession(_, True) | SetGlobal(_, True) ->
      compaction_named(installed, name)
    _ -> False
  }
  case change, replacing {
    SetSession(..), True ->
      set_selection_with(ledger, session, previous, selected, #(name, True))
    SetGlobal(..), True ->
      save_defaults(
        ledger,
        installed,
        built_in,
        installed
          |> list.filter(is_compaction)
          |> list.map(fn(other) { #(other.name, other.name == name) }),
      )
    _, _ -> record(ledger, session, change, installed, built_in)
  }
}

/// Saves global choices under the settings lock, then publishes the defaults
/// to the writer. Delivery keeps using the previous defaults until publication.
fn save_defaults(
  ledger: store.Store,
  installed: List(extension.Extension),
  built_in: List(String),
  changes: List(#(String, Bool)),
) -> Result(Nil, String) {
  let home = settings.home()
  settings_store.with_lock(home, fn() {
    let chosen =
      list.fold(changes, global_choices(), fn(chosen, change) {
        dict.insert(chosen, change.0, change.1)
      })
    save_then_publish(
      ledger,
      home,
      fn() { defaults_with(installed, built_in, chosen) },
      fn() {
        save_choices(
          "enabled",
          list.map(changes, fn(change) { #(change.0, Some(change.1)) }),
        )
      },
    )
    |> result.map_error(fn(stopped) {
      case stopped {
        Unpublished(reason) -> "saved selection awaits publication: " <> reason
        Unsaved(reason) -> reason
      }
    })
  })
}

/// Saves under the settings lock held by the caller. Only a successful save
/// can change the defaults and inherited grants visible to inbound deliveries.
pub fn save_then_publish(
  ledger: store.Store,
  home: String,
  next: fn() -> List(String),
  save: fn() -> Result(Nil, e),
) -> Result(Nil, Published(e)) {
  use _ <- result.try(save() |> result.map_error(Unsaved))
  grants.publish(ledger, home, next)
  |> result.replace(Nil)
  |> result.map_error(Unpublished)
}

/// Why `save_then_publish` stopped.
pub type Published(e) {
  /// The file was saved. Reconciliation can retry publication.
  Unpublished(String)
  /// The save failed before publication.
  Unsaved(e)
}

/// Publishes the defaults `extensions.json` resolves to when SQLite holds
/// others, as after a hand edit of the file. It checks on a reader first, so
/// it contacts the writer and takes the settings lock only for a change, and
/// it reads the file again under the lock before publishing.
pub fn reconcile_defaults(
  ledger: store.Store,
  installed: List(extension.Extension),
  default_enabled: List(String),
) -> Result(List(String), String) {
  let defaults = resolved_defaults(installed, default_enabled)
  use changed <- result.try(
    store.reading(ledger, grants.needs_reconciliation(_, defaults)),
  )
  case changed {
    False -> Ok(defaults)
    True ->
      grants.publish(ledger, settings.home(), fn() {
        resolved_defaults(installed, default_enabled)
      })
  }
}

fn save_choices(
  name: String,
  changes: List(#(String, Option(Bool))),
) -> Result(Nil, String) {
  let section =
    settings.section(
      name,
      name,
      settings.Tools,
      [],
      decode.dict(decode.string, decode.bool),
      Ok,
    )
  settings.update(
    section,
    fn(_) {
      list.map(changes, fn(change) {
        case change.1 {
          Some(value) -> settings.Set(change.0, json.bool(value))
          None -> settings.Remove(change.0)
        }
      })
    },
    Ok,
  )
  |> result.replace(Nil)
}

fn set_selection_with(
  ledger: store.Store,
  session: String,
  previous: List(extension.Extension),
  selected: List(extension.Extension),
  explicit: #(String, Bool),
) -> Result(Nil, String) {
  let changes =
    list.append(
      entered(selected, previous, True),
      entered(previous, selected, False),
    )
  write_changes(ledger, session, [explicit, ..changes])
}

/// The extensions `side` runs and `other` does not, as (name, value) pairs.
fn entered(
  side: List(extension.Extension),
  other: List(extension.Extension),
  value: Bool,
) -> List(#(String, Bool)) {
  side
  |> list.filter(fn(item) {
    !list.any(other, fn(old) { old.name == item.name })
  })
  |> list.map(fn(item) { #(item.name, value) })
}

fn write_changes(
  ledger: store.Store,
  session: String,
  changes: List(#(String, Bool)),
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(
        family.open_in(db, session) |> result.map_error(refusal.explain),
      )
      use _ <- result.try(
        list.try_each(changes, fn(change) {
          selection_sql.set_extension_enabled(
            db: db,
            session: session,
            name: change.0,
            enabled: case change.1 {
              True -> 1
              False -> 0
            },
          )
        }),
      )
      selection_sql.advance_config_revision(db: db, id: session)
    })
  })
}

/// Checks what a selection declares before anything is loaded or prepared.
/// `compose` repeats the capability check once managed contributions exist.
pub fn validate_selection(
  selected: List(extension.Extension),
) -> Result(Nil, String) {
  let names = list.map(selected, fn(ext) { ext.name })
  use _ <- result.try(
    selected
    |> list.try_each(fn(ext) {
      case
        list.find(ext.requires, fn(required) { !list.contains(names, required) })
      {
        Ok(missing) ->
          Error(ext.name <> " requires enabled extension " <> missing)
        Error(_) -> Ok(Nil)
      }
    }),
  )
  case extension.conflict(selected) {
    Some(reason) -> Error("enabled extensions have " <> reason)
    None -> Ok(Nil)
  }
}

pub type Glance {
  Glance(extension: String, value: page.Glance, url: String)
}

/// The `LinkedSummaryPlugin`s of the extensions active in `composed`, in
/// registry order. An extension that failed to load or prepare contributes
/// none, as it contributes no other callable plugin.
pub fn linked_summaries(
  composed: composition.Composition,
) -> List(fn(List(String)) -> String) {
  let failed = composition.inactive(composed) |> list.map(fn(item) { item.0 })
  composition.extensions(composed)
  |> list.filter(fn(item) { !list.contains(failed, item.name) })
  |> list.flat_map(fn(item) {
    list.filter_map(item.plugins, fn(plugin) {
      case plugin {
        extension.LinkedSummaryPlugin(summary) -> Ok(summary)
        _ -> Error(Nil)
      }
    })
  })
}

/// Read declared glances only for working loaded extensions. A failed owner
/// read fails the observation; an empty sidebar remains an observed value.
pub fn glances(
  composed: composition.Composition,
  ledger: store.Store,
  session: String,
  workspace: String,
) -> Result(List(Glance), String) {
  let failed = composition.inactive(composed) |> list.map(fn(item) { item.0 })
  let reads =
    composition.extensions(composed)
    |> list.filter(fn(item) { !list.contains(failed, item.name) })
    |> list.flat_map(fn(item) {
      item.plugins
      |> list.filter_map(fn(plugin) {
        case plugin {
          extension.GlancePlugin(read, resource_url) ->
            Ok(#(
              item.name,
              fn(ledger, session, workspace) {
                read(extension.Sidebar(
                  session:,
                  workspace:,
                  origins: worktree.origins(),
                  storage: extension.session_storage_of(item, ledger, session),
                ))
              },
              resource_url,
            ))
          _ -> Error(Nil)
        }
      })
    })
  list.try_map(list.take(reads, 16), fn(item) {
    use value <- result.try(
      albedo_protect.attempt(fn() { item.1(ledger, session, workspace) })
      |> result.replace_error("extension sidebar failed"),
    )
    use value <- result.try(value)
    Ok(Glance(
      item.0,
      page.Glance(value.title, list.take(value.rows, 12)),
      item.2(session, workspace),
    ))
  })
}

pub fn summaries(
  ledger: store.Store,
  installed: List(extension.Extension),
  quarantined: List(extension.Quarantined),
  default_enabled: List(String),
  session: String,
  composed: Option(composition.Composition),
) -> Result(List(extension.Summary), String) {
  use chosen <- result.try(overrides(storage.host(ledger), session))
  let defaults = resolved_defaults(installed, default_enabled)
  let selected = select(installed, defaults, chosen)
  use _ <- result.try(validate_selection(selected))
  let names = list.map(selected, fn(ext) { ext.name })
  let managed = case composed {
    Some(composed) -> composition.managed(composed)
    None -> []
  }
  Ok(
    list.map(installed, fn(ext) {
      let values =
        list.append(
          extension.declared(ext),
          managed
            |> list.filter(fn(item) { item.extension == ext.name })
            |> list.map(fn(item) { item.value }),
        )
      extension.Summary(
        ext.name,
        ext.description,
        list.contains(names, ext.name),
        list.key_find(chosen, ext.name) |> result.is_ok,
        list.contains(defaults, ext.name),
        list.any(ext.plugins, fn(plugin) {
          case plugin {
            extension.ContextPlugin(_)
            | extension.OwnedManagedPlugin(_)
            | extension.ManagedPlugin(_) -> True
            _ -> False
          }
        }),
        values
          |> list.flat_map(fn(value) { value.tools })
          |> list.map(fn(tool) { tool.definition.name }),
        list.flat_map(values, extension.all_python_modules),
        ext.requires,
        list.map(ext.plugins, extension.plugin_kind),
        None,
      )
    })
    |> list.append(list.map(quarantined, quarantined_summary)),
  )
}

/// What a quarantined extension shows: no capabilities, never enabled, and
/// the reason the daemon will not run it.
fn quarantined_summary(failure: extension.Quarantined) -> extension.Summary {
  extension.Summary(
    name: failure.name,
    description: failure.description,
    enabled: False,
    overridden: False,
    global_enabled: False,
    context: False,
    tools: [],
    python_modules: [],
    requires: [],
    plugins: [],
    quarantined: Some(failure.reason),
  )
}

pub fn enabled(
  ledger: store.Store,
  installed: List(extension.Extension),
  default_enabled: List(String),
  session: String,
) -> Result(List(extension.Extension), String) {
  // A live edit of extensions.json may have changed the defaults.
  use defaults <- result.try(reconcile_defaults(
    ledger,
    installed,
    default_enabled,
  ))
  use overrides <- result.try(overrides(storage.host(ledger), session))
  let selected = select(installed, defaults, overrides)
  use _ <- result.try(validate_selection(selected))
  Ok(selected)
}

pub fn overrides(
  ledger: storage.Storage,
  session: String,
) -> Result(List(#(String, Bool)), String) {
  storage.reading(ledger, fn(connection) {
    selection_sql.overrides(db: connection, session: session)
    |> result.map(
      list.map(_, fn(row) {
        let name = row.name
        let enabled = row.enabled
        #(name, enabled == 1)
      }),
    )
  })
}

/// The Python modules a spare imports ahead of adoption: those the harness
/// base and the built-in default selection declare. Users' changes to the
/// defaults are left out so the list stays fixed for the daemon's life, and
/// one zygote serves every spare; a module it misses loads at adoption.
pub fn preload_modules(
  harness: extension.Extension,
  installed: List(extension.Extension),
  defaults: List(String),
) -> List(String) {
  composition.declared_python_modules([
    harness,
    ..select(installed, defaults, [])
  ])
}

/// A compaction strategy the session enabled by name displaces one that only
/// the defaults enable, as with a default strategy installed after the choice.
/// A name no installed extension has selects nothing, so a saved choice for
/// `python`, an extension in earlier releases and now the harness base every
/// session composes, is satisfied and ignored.
pub fn select(
  installed: List(extension.Extension),
  defaults: List(String),
  overrides: List(#(String, Bool)),
) -> List(extension.Extension) {
  let selected =
    list.filter(installed, fn(ext) {
      list.key_find(overrides, ext.name)
      |> result.unwrap(list.contains(defaults, ext.name))
    })
  let chosen = fn(ext: extension.Extension) {
    list.key_find(overrides, ext.name) == Ok(True)
  }
  exclusive(selected, is_compaction, chosen)
}
