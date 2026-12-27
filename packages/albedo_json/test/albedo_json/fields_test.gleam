//// The emptiness and object checks also answer for Erlang terms a JSON parse
//// never produces, such as the other null aliases, tuples and atom keys.

import albedo_bytes/term
import albedo_json/fields
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list

fn atom(name: String) -> Dynamic {
  atom.to_dynamic(atom.create(name))
}

pub fn object_fields_keeps_maps_with_only_string_keys_test() -> Nil {
  assert fields.object_fields(dynamic.properties([])) == Ok(dict.new())
  let nested = dynamic.list([dynamic.int(1), dynamic.properties([])])
  let object =
    dynamic.properties([
      #(dynamic.string("content"), dynamic.string("hello")),
      #(dynamic.string("opaque"), nested),
    ])
  assert fields.object_fields(object)
    == Ok(
      dict.from_list([
        #("content", dynamic.string("hello")),
        #("opaque", nested),
      ]),
    )
  assert fields.put(object, "content", term.json_null())
    == Ok(
      dynamic.properties([
        #(dynamic.string("content"), term.json_null()),
        #(dynamic.string("opaque"), nested),
      ]),
    )
  let refused = [
    term.json_null(),
    dynamic.list([]),
    dynamic.int(42),
    dynamic.string("x"),
    dynamic.properties([#(atom("content"), dynamic.string("hello"))]),
    dynamic.properties([
      #(dynamic.string("content"), dynamic.string("hello")),
      #(dynamic.int(1), term.json_null()),
    ]),
  ]
  assert list.all(refused, fn(value) {
    fields.object_fields(value) == Error(dict.new())
    && fields.put(value, "content", term.json_null()) == Error(Nil)
  })
}
