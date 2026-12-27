// These boundary-parser cases exercise malformed schema positions and scalar
// representations beyond the HTTP scenario's string header and array rejection.
import albedo_ext_mcp/protocol/param_headers
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list

pub fn nested_headers_follow_sorted_property_paths_test() -> Nil {
  let schema =
    input(
      "{
    \"properties\": {
      \"z\": {\"type\": \"boolean\", \"x-mcp-header\": \"Flag\"},
      \"a\": {\"properties\": {
        \"z\": {\"type\": \"integer\", \"x-mcp-header\": \"Count\"},
        \"a\": {\"type\": \"string\", \"x-mcp-header\": \"Text\"}
      }}
    }
  }",
    )
  let assert Ok(headers) = param_headers.parse(schema)
  assert headers
    == [
      #(["a", "a"], "Text"),
      #(["a", "z"], "Count"),
      #(["z"], "Flag"),
    ]
  assert param_headers.values(
      headers,
      input(
        "{
    \"a\": {\"a\": \"é\\nquoted\\\"\", \"z\": -123456789012345678901234567890},
    \"z\": false
  }",
      ),
    )
    == [
      #("Mcp-Param-Text", "é\nquoted\""),
      #("Mcp-Param-Count", "-123456789012345678901234567890"),
      #("Mcp-Param-Flag", "false"),
    ]
}

pub fn annotations_outside_property_paths_are_rejected_test() -> Nil {
  list.each(
    [
      "{\"type\":\"string\",\"x-mcp-header\":\"Root\"}",
      "{\"allOf\":[{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"A\"}}}]}",
      "{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"A\",\"default\":{\"x-mcp-header\":\"Hidden\"}}}}",
      "{\"properties\":[{\"type\":\"string\",\"x-mcp-header\":\"A\"}]}",
      "{\"properties\":{\"x-mcp-header\":{\"type\":\"string\"}}}",
    ],
    fn(schema) {
      assert param_headers.parse(input(schema)) == Error(Nil)
    },
  )
}

pub fn malformed_and_duplicate_annotations_are_rejected_test() -> Nil {
  list.each(
    [
      "{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Name\"},\"b\":{\"properties\":{\"c\":{\"type\":\"integer\",\"x-mcp-header\":\"nAME\"}}}}}",
      "{\"properties\":{\"a\":{\"type\":\"number\",\"x-mcp-header\":\"A\"}}}",
      "{\"properties\":{\"a\":{\"type\":[\"string\",\"null\"],\"x-mcp-header\":\"A\"}}}",
      "{\"properties\":{\"a\":{\"x-mcp-header\":\"A\"}}}",
      "{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":null}}}",
      "{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":17}}}",
      "{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":{}}}}",
    ],
    fn(schema) {
      assert param_headers.parse(input(schema)) == Error(Nil)
    },
  )
  list.each(
    ["", "has space", "é", "colon:", "slash/", "line\n", "tab\t"],
    fn(name) {
      let schema =
        object([
          #(
            "properties",
            object([
              #(
                "a",
                object([
                  #("type", dynamic.string("string")),
                  #("x-mcp-header", dynamic.string(name)),
                ]),
              ),
            ]),
          ),
        ])
      assert param_headers.parse(schema) == Error(Nil)
    },
  )
}

pub fn absent_and_non_scalar_values_are_omitted_test() -> Nil {
  let headers = [#(["a", "value"], "Value")]
  list.each(
    [
      "null", "[]", "17", "{}", "{\"a\":null}", "{\"a\":[]}", "{\"a\":{}}",
      "{\"a\":{\"value\":null}}", "{\"a\":{\"value\":1.0}}",
      "{\"a\":{\"value\":[]}}", "{\"a\":{\"value\":{}}}",
    ],
    fn(arguments) {
      assert param_headers.values(headers, input(arguments)) == []
    },
  )
  assert param_headers.values(headers, input("{\"a\":{\"value\":true}}"))
    == [#("Mcp-Param-Value", "true")]
  assert param_headers.values(headers, input("{\"a\":{\"value\":\"\"}}"))
    == [#("Mcp-Param-Value", "")]
  // This validates annotation policy, rather than the entire JSON Schema.
  list.each(["null", "[]", "false", "{\"properties\":42}"], fn(schema) {
    assert param_headers.parse(input(schema)) == Ok([])
  })
}

fn input(source: String) -> Dynamic {
  let assert Ok(value) = json.parse(source, decode.dynamic)
  value
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  dynamic.properties(
    list.map(fields, fn(field) { #(dynamic.string(field.0), field.1) }),
  )
}
