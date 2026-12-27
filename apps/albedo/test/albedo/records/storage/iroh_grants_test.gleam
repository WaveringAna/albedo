//// `iroh-grants.json` holds who is paired and who was revoked. A field lost
//// or misread on the way to disk and back silently unpairs a browser,
//// re-admits a revoked one, or moves the relay. The file's text is written
//// and read by the pure `encode` and `decode`, so this checks them directly:
//// every generated value reads back equal; a document of another version is
//// refused; unknown fields, which a newer daemon may add, are ignored without
//// disturbing known ones; a version 1 file from before the automatic relay
//// choice, which has no `automatic_relay` field, keeps the relay those
//// daemons used; and arbitrary or truncated text never crashes the reader.
////
//// Daemons that read only version 1 ignore `automatic_relay`, so the file
//// `encode` writes must not be version 1: such a daemon refuses it rather
//// than start the helper on another relay than the apps paired through.

import albedo/records/storage/iroh_grants.{
  type Browser, type Grants, Browser, Grants,
}
import albedo_property
import gleam/dict
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

fn text() -> qcheck.Generator(String) {
  qcheck.from_weighted_generators(#(3, qcheck.string()), [
    #(
      1,
      qcheck.from_generators(qcheck.return(""), [
        qcheck.return("\""),
        qcheck.return("\\"),
        qcheck.return("\u{0}"),
        qcheck.return("é名🙂"),
        qcheck.return("https://relay.example/"),
      ]),
    ),
  ])
}

fn id() -> qcheck.Generator(String) {
  qcheck.from_weighted_generators(
    #(3, qcheck.from_generators(qcheck.return("a"), [qcheck.return("b")])),
    [#(1, text())],
  )
}

fn time() -> qcheck.Generator(Int) {
  qcheck.from_generators(qcheck.bounded_int(-10, 10), [
    qcheck.bounded_int(1_700_000_000, 1_800_000_000),
    qcheck.return(9_007_199_254_740_993),
  ])
}

fn browser() -> qcheck.Generator(Browser) {
  qcheck.map4(id(), text(), time(), time(), Browser)
}

fn grants() -> qcheck.Generator(Grants) {
  use #(enabled, browsers, revoked) <- qcheck.bind(qcheck.tuple3(
    qcheck.bool(),
    qcheck.from_weighted_generators(
      #(4, qcheck.generic_list(browser(), qcheck.bounded_int(0, 4))),
      [#(1, qcheck.generic_list(browser(), qcheck.bounded_int(20, 40)))],
    ),
    qcheck.generic_list(id(), qcheck.bounded_int(0, 4)),
  ))
  use #(web_url, relay, automatic_relay) <- qcheck.map(qcheck.tuple3(
    qcheck.option_from(text()),
    qcheck.option_from(text()),
    qcheck.option_from(text()),
  ))
  Grants(
    enabled:,
    mesh_paused: !enabled,
    browsers: list.map(browsers, fn(browser) { #(browser.id, browser) })
      |> dict.from_list,
    revoked:,
    web_url:,
    relay:,
    automatic_relay:,
  )
}

pub fn grants_read_back_as_written_test() -> Nil {
  albedo_property.run(800, grants(), fn(grants) {
    let text = iroh_grants.encode(grants)
    assert iroh_grants.decode(text) == Ok(grants) as string.inspect(grants)
    let assert Ok(version) =
      json.parse(text, decode.at(["version"], decode.int))
    assert version != 1 as text
  })
}

// ---- Documents written independently of `encode` ----

fn value() -> qcheck.Generator(Json) {
  qcheck.from_generators(qcheck.return(json.null()), [
    qcheck.map(qcheck.bool(), json.bool),
    qcheck.map(qcheck.bounded_int(-5, 5), json.int),
    qcheck.map(text(), json.string),
    qcheck.return(json.preprocessed_array([])),
    qcheck.return(json.object([#("version", json.int(2))])),
  ])
}

/// Fields a newer daemon might add: names that are not known fields.
fn extras() -> qcheck.Generator(List(#(String, Json))) {
  qcheck.generic_list(
    qcheck.tuple2(
      qcheck.from_generators(qcheck.return("future"), [
        qcheck.return("Version"),
        qcheck.return("browsers_v2"),
        qcheck.return("id "),
        qcheck.return(""),
      ]),
      value(),
    ),
    qcheck.bounded_int(0, 3),
  )
}

fn optional(key: String, value: Option(String)) -> List(#(String, Json)) {
  case value {
    Some(value) -> [#(key, json.string(value))]
    None -> []
  }
}

/// `grants` as a daemon would write them. With `earlier`, with no
/// `automatic_relay`, as daemons from before the automatic relay choice
/// wrote them.
fn document(
  version: Int,
  grants: Grants,
  extra: List(#(String, Json)),
  browser_extra: List(#(String, Json)),
  earlier: Bool,
) -> String {
  let browsers =
    dict.values(grants.browsers)
    |> list.map(fn(browser) {
      json.object(
        list.append(browser_extra, [
          #("last_connected_at", json.int(browser.last_connected_at)),
          #("paired_at", json.int(browser.paired_at)),
          #("name", json.string(browser.name)),
          #("id", json.string(browser.id)),
        ]),
      )
    })
  json.object(
    list.flatten([
      extra,
      case earlier {
        True -> []
        False -> [
          #(
            "automatic_relay",
            json.nullable(grants.automatic_relay, json.string),
          ),
        ]
      },
      optional("relay", grants.relay),
      optional("web_url", grants.web_url),
      [
        #("revoked", json.array(grants.revoked, json.string)),
        #("browsers", json.preprocessed_array(browsers)),
        #("enabled", json.bool(grants.enabled)),
        #("version", json.int(version)),
      ],
    ]),
  )
  |> json.to_string
}

pub fn unknown_fields_are_ignored_and_other_versions_refused_test() -> Nil {
  let generator =
    qcheck.tuple5(
      grants(),
      qcheck.from_weighted_generators(#(3, qcheck.bounded_int(1, 2)), [
        #(1, qcheck.bounded_int(-2, 4)),
      ]),
      extras(),
      extras(),
      qcheck.bool(),
    )
  albedo_property.run(800, generator, fn(input) {
    let #(grants, version, extra, browser_extra, earlier) = input
    let read =
      iroh_grants.decode(document(
        version,
        grants,
        extra,
        browser_extra,
        earlier,
      ))
    let expected = case version, earlier {
      // Those daemons used this relay with none saved, and apps paired
      // through it must keep reaching the helper.
      1, True ->
        Ok(
          Grants(
            ..grants,
            automatic_relay: Some("https://use1-1.relay.n0.iroh.link/"),
          ),
        )
      1, False | 2, False -> Ok(grants)
      // Version 2 always carries the choice, null before one is made.
      _, _ -> Error(Nil)
    }
    assert read == expected as string.inspect(input)
  })
}

fn tree(depth: Int) -> qcheck.Generator(Json) {
  case depth {
    0 -> value()
    _ ->
      qcheck.from_generators(value(), [
        qcheck.map(
          qcheck.generic_list(tree(depth - 1), qcheck.bounded_int(0, 3)),
          json.preprocessed_array,
        ),
        qcheck.map(
          qcheck.generic_list(
            qcheck.tuple2(
              qcheck.from_generators(qcheck.return("version"), [
                qcheck.return("enabled"),
                qcheck.return("browsers"),
                qcheck.return("revoked"),
                qcheck.return("id"),
                qcheck.return("paired_at"),
                qcheck.return("web_url"),
                text(),
              ]),
              tree(depth - 1),
            ),
            qcheck.bounded_int(0, 5),
          ),
          json.object,
        ),
      ])
  }
}

pub fn any_text_is_read_or_refused_without_crashing_test() -> Nil {
  let generator =
    qcheck.from_generators(qcheck.map(tree(3), json.to_string), [
      qcheck.string(),
      qcheck.map2(grants(), qcheck.small_non_negative_int(), fn(grants, cut) {
        string.drop_end(iroh_grants.encode(grants), cut)
      }),
    ])
  albedo_property.run(1500, generator, fn(text) {
    let _ = iroh_grants.decode(text)
    Nil
  })
}
