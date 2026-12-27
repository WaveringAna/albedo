//// Import the previous per-session files once, then keep session choices in
//// the database. The file owner removes imported fields after the SQL commit.

import albedo/assembly/composition/capability_catalog
import albedo/generated/sql/records/storage/sessions/session_rows_sql
import albedo/generated/sql/session/registry/session_preferences_sql
import albedo/records/storage/sessions/session_configuration
import albedo/runtime/catalog as session_catalog
import albedo_sdk/settings_store
import albedo_sdk/store
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string

pub type PreferencesImport {
  PreferencesImport(
    pinned: List(String),
    archived: List(String),
    opens: List(#(String, Int)),
    choices: List(#(String, String, String, Bool)),
  )
}

/// Decode the previous documents before the native owner calls the SQL import.
fn decode_import(
  picker: Dynamic,
  capabilities: Dynamic,
) -> Result(PreferencesImport, Nil) {
  let picker_decoder = {
    use pinned <- decode.optional_field("pinned", [], identifiers())
    use archived <- decode.optional_field("archived", [], identifiers())
    use opens <- decode.optional_field(
      "opens",
      dict.new(),
      decode.dict(identifier(), count()),
    )
    decode.success(#(pinned, archived, opens))
  }
  use #(pinned, archived, opens) <- result.try(
    decode.run(picker, picker_decoder) |> result.replace_error(Nil),
  )
  let scopes = {
    use skills <- decode.optional_field(
      "skills",
      dict.new(),
      decode.dict(identifier(), decode.bool),
    )
    use instructions <- decode.optional_field(
      "instructions",
      dict.new(),
      decode.dict(identifier(), decode.bool),
    )
    use mcp <- decode.optional_field(
      "mcp",
      dict.new(),
      decode.dict(identifier(), decode.bool),
    )
    decode.success([
      #("skills", skills),
      #("instructions", instructions),
      #("mcp", mcp),
    ])
  }
  let choices_decoder = {
    use sessions <- decode.optional_field(
      "sessions",
      dict.new(),
      decode.dict(identifier(), scopes),
    )
    decode.success(sessions)
  }
  use sessions <- result.try(
    decode.run(capabilities, choices_decoder) |> result.replace_error(Nil),
  )
  let choices =
    sessions
    |> dict.to_list
    |> list.flat_map(fn(entry) {
      let #(session, kinds) = entry
      list.flat_map(kinds, fn(kind) {
        kind.1
        |> dict.to_list
        |> list.map(fn(choice) { #(session, kind.0, choice.0, choice.1) })
      })
    })
  Ok(PreferencesImport(pinned, archived, dict.to_list(opens), choices))
}

fn identifier() -> decode.Decoder(String) {
  use value <- decode.then(decode.string)
  case string.code_unit_size(value) > 0 && string.code_unit_size(value) <= 512 {
    True -> decode.success(value)
    False -> decode.failure("", "session preference identifier")
  }
}

fn identifiers() -> decode.Decoder(List(String)) {
  use values <- decode.then(decode.list(identifier()))
  let unique =
    list.fold(values, dict.new(), fn(unique, id) {
      dict.insert(unique, id, Nil)
    })
  case list.length(values) == dict.size(unique) {
    True -> decode.success(values)
    False -> decode.failure([], "unique session preference identifiers")
  }
}

fn count() -> decode.Decoder(Int) {
  use value <- decode.then(decode.int)
  case value >= 0 {
    True -> decode.success(value)
    False -> decode.failure(0, "nonnegative session opening count")
  }
}

pub fn migrate(
  home: String,
  inventory: session_catalog.Inventory,
) -> Result(Nil, String) {
  migrate_files(home, fn(saved) {
    let ledger = inventory.ledger
    use imported <- result.try(
      store.query(ledger, fn(db) {
        use _ <- result.try(session_preferences_sql.create_import_marker(db: db))
        session_preferences_sql.import_version(db: db)
      }),
    )
    case imported {
      [_] -> Ok(Nil)
      _ -> import_preferences(home, inventory, saved)
    }
  })
}

fn import_preferences(
  home: String,
  inventory: session_catalog.Inventory,
  saved: PreferencesImport,
) -> Result(Nil, String) {
  let ledger = inventory.ledger
  let grouped =
    list.fold(saved.choices, dict.new(), fn(groups, entry) {
      let prior = dict.get(groups, entry.0) |> result.unwrap([])
      dict.insert(groups, entry.0, [#(entry.1, entry.2, entry.3), ..prior])
    })
  use choices <- result.try(
    list.try_fold(dict.to_list(grouped), [], fn(choices, entry) {
      resolve_session_choices(home, inventory, choices, entry.0, entry.1)
    }),
  )
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(
        list.try_each(
          list.index_map(saved.pinned, fn(id, order) { #(id, order) }),
          fn(pin) {
            session_preferences_sql.import_pin(
              db: db,
              pin_order: Some(pin.1),
              session: pin.0,
            )
          },
        ),
      )
      use _ <- result.try(
        list.try_each(saved.archived, fn(id) {
          session_preferences_sql.import_archive(db: db, session: id)
        }),
      )
      use _ <- result.try(
        list.try_each(saved.opens, fn(entry) {
          session_preferences_sql.import_open_count(
            db: db,
            opens: entry.1,
            session: entry.0,
          )
        }),
      )
      use _ <- result.try(
        list.try_each(choices, fn(entry) {
          session_configuration.store_selection_in(db, entry.0, entry.1)
        }),
      )
      use _ <- result.try(session_preferences_sql.bump_imported_revisions(
        db: db,
      ))
      session_preferences_sql.mark_imported(db: db)
    })
  })
}

fn resolve_session_choices(
  home: String,
  inventory: session_catalog.Inventory,
  choices: List(#(String, session_configuration.Choice)),
  session: String,
  entries: List(#(String, String, Bool)),
) -> Result(List(#(String, session_configuration.Choice)), String) {
  use exists <- result.try(
    store.reading(inventory.ledger, session_rows_sql.exists(
      db: _,
      session: session,
    )),
  )
  case exists {
    [] -> Ok(choices)
    _ -> {
      use catalog <- result.try(
        session_catalog.inspect(home, inventory, session)
        |> result.map_error(session_catalog.failure_text),
      )
      let resolved =
        list.map(entries, fn(entry) {
          let #(kind, key, enabled) = entry
          let candidate_kind = case kind {
            "skills" -> capability_catalog.Skill
            "instructions" -> capability_catalog.Instruction
            "mcp" -> capability_catalog.Mcp
            _ -> capability_catalog.Extension
          }
          let candidate =
            catalog.candidates
            |> list.find(fn(candidate) {
              candidate.kind == candidate_kind
              && candidate.preference_key == Some(key)
            })
            |> result.map(fn(candidate) { candidate.id })
            |> result.unwrap(
              "unresolved-" <> session_catalog.fingerprint(kind <> ":" <> key),
            )
          #(
            session,
            session_configuration.Choice(kind, candidate, key, enabled),
          )
        })
      Ok(list.append(resolved, choices))
    }
  }
}

/// Read the preferences saved in `picker.json` and `capabilities.json` under
/// the settings lock, hand them to `apply`, and then drop the imported keys
/// from those files when `apply` succeeds. A settings failure or a crash
/// answers its settings error.
fn migrate_files(
  home: String,
  apply: fn(PreferencesImport) -> Result(Nil, String),
) -> Result(Nil, String) {
  use <- settings_store.with_lock(home)
  use <- settings_store.guarded
  let picker = settings_store.read(home, "picker.json")
  let caps = settings_store.read(home, "capabilities.json")
  use saved <- result.try(
    decode_import(
      settings_store.to_dynamic(picker),
      settings_store.to_dynamic(caps),
    )
    |> result.replace_error("saved session preferences are malformed"),
  )
  use Nil <- result.try(apply(saved))
  let picker_keys = ["pinned", "archived", "opens"]
  let changed =
    list.any(picker_keys, dict.has_key(picker, _))
    || dict.has_key(caps, "sessions")
  case changed {
    True -> {
      let _committed =
        settings_store.commit_group(
          home,
          dict.from_list([
            #(
              "picker.json",
              settings_store.to_dynamic(dict.drop(picker, picker_keys)),
            ),
            #(
              "capabilities.json",
              settings_store.to_dynamic(dict.delete(caps, "sessions")),
            ),
          ]),
        )
      Nil
    }
    False -> Nil
  }
  Ok(Nil)
}
