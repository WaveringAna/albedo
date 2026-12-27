//// One page of a server's resources as a session reads it: every field the
//// server sent is cut to its bound, fields the spec does not name and items
//// without their URI are left out, the reply stays within its byte limit,
//// and the server's cursor comes back untouched, or the page is refused when
//// the cursor alone does not fit.

import albedo_ext_mcp/resources/resources_listing.{Resources, Templates}
import albedo_property
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

const bounds = [
  #("uri", 2048),
  #("uriTemplate", 2048),
  #("name", 512),
  #("title", 512),
  #("description", 2048),
  #("mimeType", 256),
]

/// Text from empty to well past every bound, multibyte included.
fn text() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return(""), [
    qcheck.return("é"),
    qcheck.map(qcheck.bounded_int(1020, 1030), string.repeat("é", _)),
    qcheck.map(qcheck.bounded_int(250, 260), string.repeat("x", _)),
  ])
}

/// One item of `listing`: mostly with its identifier, some of the spec's
/// other fields, sometimes a field it does not name or the other listing's
/// identifier, sometimes a value that is not text.
fn item(identifier: String) -> qcheck.Generator(json.Json) {
  let field =
    qcheck.tuple3(
      qcheck.from_generators(qcheck.return("uri"), [
        qcheck.return("uriTemplate"),
        qcheck.return("name"),
        qcheck.return("title"),
        qcheck.return("description"),
        qcheck.return("mimeType"),
        qcheck.return("_meta"),
      ]),
      text(),
      qcheck.bool(),
    )
  let named =
    qcheck.from_generators(
      qcheck.map(text(), fn(text) { [#(identifier, text, True)] }),
      [
        qcheck.map(text(), fn(text) { [#(identifier, text, True)] }),
        qcheck.map(text(), fn(text) { [#(identifier, text, True)] }),
        qcheck.return([]),
      ],
    )
  use #(named, fields) <- qcheck.map(qcheck.tuple2(
    named,
    qcheck.generic_list(
      elements_from: field,
      length_from: qcheck.bounded_int(0, 6),
    ),
  ))
  list.append(fields, named)
  |> list.map(fn(field) {
    let value = case field.2 {
      True -> json.string(field.1)
      False -> json.int(string.length(field.1))
    }
    #(field.0, value)
  })
  |> dict.from_list
  |> dict.to_list
  |> json.object
}

fn parse(value: json.Json) -> Dynamic {
  let assert Ok(parsed) = json.parse(json.to_string(value), decode.dynamic)
  parsed
}

/// A server's page of `key` with `items`, and `cursor` when there is one.
fn server_page(
  key: String,
  items: List(json.Json),
  cursor: Option(String),
) -> Dynamic {
  let next = case cursor {
    Some(cursor) -> [#("nextCursor", json.string(cursor))]
    None -> []
  }
  parse(json.object([#(key, json.preprocessed_array(items)), ..next]))
}

/// The string fields of an item the reference keeps, each cut to its bound.
fn reference(
  item: Dynamic,
  identifier: String,
) -> Result(List(#(String, String)), Nil) {
  let assert Ok(fields) =
    decode.run(item, decode.dict(decode.string, decode.dynamic))
  let kept =
    dict.to_list(fields)
    |> list.filter_map(fn(field) {
      case list.key_find(bounds, field.0), decode.run(field.1, decode.string) {
        Ok(bound), Ok(text)
          if field.0 == identifier
          || field.0 != "uri"
          && field.0 != "uriTemplate"
        -> Ok(#(field.0, cut(text, bound)))
        _, _ -> Error(Nil)
      }
    })
  case list.key_find(kept, identifier) {
    Ok(_) -> Ok(list.sort(kept, fn(a, b) { string.compare(a.0, b.0) }))
    Error(Nil) -> Error(Nil)
  }
}

/// `text` cut to at most `bound` bytes on a character boundary.
fn cut(text: String, bound: Int) -> String {
  case string.code_unit_size(text) <= bound {
    True -> text
    False -> cut(string.drop_end(text, 1), bound)
  }
}

/// No cursor, a short one, or one of about `limit` bytes, where a page stops
/// fitting.
fn cursor(limit: Int) -> qcheck.Generator(Option(String)) {
  qcheck.from_generators(qcheck.return(None), [
    qcheck.map(text(), Some),
    qcheck.map(qcheck.bounded_int(limit - 100, limit + 10), fn(size) {
      Some(string.repeat("c", size))
    }),
  ])
}

pub fn a_page_keeps_bounded_spec_fields_within_its_limit_test() -> Nil {
  let generator = {
    use templates <- qcheck.bind(qcheck.bool())
    use limit <- qcheck.bind(qcheck.bounded_int(3000, 30_000))
    let identifier = case templates {
      True -> "uriTemplate"
      False -> "uri"
    }
    qcheck.tuple4(
      qcheck.return(templates),
      qcheck.generic_list(
        elements_from: item(identifier),
        length_from: qcheck.bounded_int(0, 20),
      ),
      cursor(limit),
      qcheck.return(limit),
    )
  }
  use #(templates, items, cursor, limit) <- albedo_property.run(100, generator)
  let #(listing, key, identifier) = case templates {
    True -> #(Templates, "resourceTemplates", "uriTemplate")
    False -> #(Resources, "resources", "uri")
  }
  let answered =
    resources_listing.page(listing, key, server_page(key, items, cursor), limit)
  let fits =
    string.code_unit_size(json.to_string(json.nullable(cursor, json.string)))
    + resources_listing.envelope
    <= limit
  case answered {
    Error(reason) -> {
      assert !fits
      assert string.code_unit_size(reason) <= 256
    }
    Ok(reply) -> {
      assert fits
      kept_within(reply, items, cursor, limit, templates, identifier)
    }
  }
}

fn kept_within(
  reply: json.Json,
  items: List(json.Json),
  cursor: Option(String),
  limit: Int,
  templates: Bool,
  identifier: String,
) -> Nil {
  let text = json.to_string(reply)
  assert string.code_unit_size(text) <= limit
  let read = parse(reply)
  let expected =
    list.filter_map(items, fn(item) { reference(parse(item), identifier) })
  let got =
    page_items(read, case templates {
      True -> "templates"
      False -> "resources"
    })
    |> list.map(fn(item) {
      let assert Ok(fields) =
        decode.run(item, decode.dict(decode.string, decode.string))
      dict.to_list(fields) |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    })
  assert list.take(expected, list.length(got)) == got
  let assert Ok(truncated) =
    decode.run(read, decode.at(["truncated"], decode.bool))
  assert truncated == { list.length(got) < list.length(expected) }
  let assert Ok(next) =
    decode.run(read, decode.at(["next_cursor"], decode.optional(decode.string)))
  assert next == cursor
}

fn page_items(reply: Dynamic, field: String) -> List(Dynamic) {
  let assert Ok(items) =
    decode.run(reply, decode.at([field], decode.list(decode.dynamic)))
  items
}
