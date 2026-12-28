//// Check declared defaults before loading a section. Boolean settings accept
//// JSON booleans only; omission and null inherit.

import albedo_bytes/ids
import albedo_file
import albedo_property
import albedo_protect
import albedo_sdk/settings
import albedo_sdk/settings/declared
import albedo_sdk/settings_store
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/list
import gleam/result
import qcheck

pub fn all_declared_defaults_must_be_valid_test() -> Nil {
  use #(low, high) <- albedo_property.run(
    50,
    qcheck.tuple2(qcheck.bounded_int(-1, 3), qcheck.bounded_int(3, 7)),
  )
  let fields = [
    settings.field(settings.whole("low", "Low", "", low, 0, 2)),
    settings.field(settings.whole("high", "High", "", high, 4, 6)),
  ]
  let declaration =
    settings.Declaration("example", "Example", settings.Tools, fields, fn(_) {
      Ok(Nil)
    })
  let valid_low = low >= 0 && low <= 2
  let valid_high = high >= 4 && high <= 6
  assert result.is_ok(settings.sound(declaration))
    == { valid_low && valid_high }
}

pub fn boolean_settings_validate_and_project_test_() -> albedo_property.Timed {
  albedo_property.within(3600, fn() {
    use #(default, value) <- albedo_property.run(
      100,
      qcheck.tuple2(qcheck.bool(), qcheck.bool()),
    )
    let setting =
      settings.toggle("enabled", "Enabled", "Whether enabled.", default)
    let section =
      settings.section(
        "example",
        "Example",
        settings.Tools,
        [settings.field(setting)],
        {
          use enabled <- settings.value(setting)
          decode.success(enabled)
        },
        fn(value) { Ok(value) },
      )
    let assert Ok(actual) =
      settings.parse(
        section,
        dynamic.properties([#(dynamic.string("enabled"), dynamic.bool(value))]),
      )
    assert actual == value
    let assert Ok(inherited) = settings.parse(section, dynamic.properties([]))
    assert inherited == default
    let assert Ok(reset) =
      settings.parse(
        section,
        dynamic.properties([#(dynamic.string("enabled"), settings_store.null())]),
      )
    assert reset == default

    let declaration = settings.declaration(section)
    assert settings.sound(declaration) == Ok(Nil)
    let declared_section = declared.Declared("Example settings.", declaration)
    let projected = declared.project([declared_section], dynamic.properties([]))
    let assert Ok([projected_section]) =
      decode.run(
        projected,
        decode.at(["sections"], decode.list(decode.dynamic)),
      )
    let assert Ok([projected_field]) =
      decode.run(
        projected_section,
        decode.at(["fields"], decode.list(decode.dynamic)),
      )
    assert decode.run(projected_field, decode.at(["kind"], decode.string))
      == Ok("boolean")
    assert decode.run(projected_field, decode.at(["default"], decode.bool))
      == Ok(default)

    let boolean_patch =
      dynamic.properties([
        #(
          dynamic.string("example"),
          dynamic.properties([#(dynamic.string("enabled"), dynamic.bool(value))]),
        ),
      ])
    let assert Ok(patched) =
      declared.patch([declared_section], dynamic.properties([]), boolean_patch)
    assert decode.run(patched, decode.at(["example", "enabled"], decode.bool))
      == Ok(value)

    let reset_patch =
      dynamic.properties([
        #(
          dynamic.string("example"),
          dynamic.properties([
            #(dynamic.string("enabled"), settings_store.null()),
          ]),
        ),
      ])
    let assert Ok(reset_document) =
      declared.patch([declared_section], patched, reset_patch)
    let assert Ok(sections) =
      decode.run(reset_document, decode.dict(decode.string, decode.dynamic))
    let assert Ok(reset_value) =
      settings.parse(
        section,
        dict.get(sections, "example") |> result.unwrap(dynamic.properties([])),
      )
    assert reset_value == default

    let invalid_values = [
      dynamic.int(1),
      dynamic.string("true"),
      dynamic.properties([]),
    ]
    assert list.all(invalid_values, fn(invalid) {
      let document =
        dynamic.properties([
          #(
            dynamic.string("example"),
            dynamic.properties([
              #(dynamic.string("enabled"), dynamic.bool(False)),
            ]),
          ),
        ])
      let changes =
        dynamic.properties([
          #(
            dynamic.string("example"),
            dynamic.properties([#(dynamic.string("enabled"), invalid)]),
          ),
        ])
      assert declared.patch([declared_section], document, changes)
        |> result.is_error
      assert decode.run(
          document,
          decode.at(["example", "enabled"], decode.bool),
        )
        == Ok(False)
      True
    })
  })
}

pub fn non_json_replacement_refuses_the_whole_group_test() -> Nil {
  let home = "/tmp/albedo-sdk-settings-" <> ids.random_hex(12)
  let assert Ok(Nil) = albedo_file.ensure_directory(home)
  use <- albedo_protect.finally(after: fn() { albedo_file.delete_tree(home) })
  let assert Ok(Nil) =
    settings_store.with_lock(home, fn() {
      let config = dict.from_list([#("saved", True)])
      let assert Ok(Nil) =
        settings_store.commit(
          home,
          dict.from_list([#("config.json", settings_store.to_dynamic(config))]),
        )
      let invalid =
        settings_store.to_dynamic(dict.from_list([#("bad", fn() { Nil })]))
      assert settings_store.commit(
          home,
          dict.from_list([
            #("config.json", settings_store.to_dynamic(dict.new())),
            #("creds.json", invalid),
          ]),
        )
        == Error(settings_store.Refused)
      assert settings_store.load(home, "config.json")
        == Ok(dict.map_values(config, fn(_, value) { dynamic.bool(value) }))
      Ok(Nil)
    })
  Nil
}
