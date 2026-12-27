/// MCP parameter-header annotations and call argument projection.
import albedo_http
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/result
import gleam/set
import gleam/string

pub type Header =
  #(List(String), String)

type Value {
  Object(Dict(String, Value))
  Array(List(Value))
  Text(String)
  Integer(Int)
  Boolean(Bool)
  Other
}

/// Validate annotations anywhere in the schema, accepting them only on scalar
/// properties reached exclusively through `properties`.
pub fn parse(schema: Dynamic) -> Result(List(Header), Nil) {
  let schema = decode_value(schema)
  use headers <- result.try(collect(schema, []))
  let names = list.map(headers, fn(header) { string.lowercase(header.1) })
  case
    annotation_count(schema) == list.length(headers)
    && set.size(set.from_list(names)) == list.length(names)
  {
    True -> Ok(headers)
    False -> Error(Nil)
  }
}

fn decode_value(value: Dynamic) -> Value {
  case decode.run(value, decode.dict(decode.string, decode.dynamic)) {
    Ok(fields) ->
      Object(dict.map_values(fields, fn(_, child) { decode_value(child) }))
    Error(_) -> {
      case decode.run(value, decode.list(decode.dynamic)) {
        Ok(items) -> Array(list.map(items, decode_value))
        Error(_) -> {
          decode.run(
            value,
            decode.one_of(decode.map(decode.string, Text), or: [
              decode.map(decode.int, Integer),
              decode.map(decode.bool, Boolean),
              decode.success(Other),
            ]),
          )
          |> result.unwrap(Other)
        }
      }
    }
  }
}

fn collect(value: Value, path: List(String)) -> Result(List(Header), Nil) {
  case value {
    Object(fields) ->
      case dict.get(fields, "properties") {
        Ok(Object(properties)) -> collect_properties(properties, path)
        _ -> Ok([])
      }
    _ -> Ok([])
  }
}

fn collect_properties(
  properties: Dict(String, Value),
  path: List(String),
) -> Result(List(Header), Nil) {
  properties
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.try_map(fn(property) {
    let path = list.append(path, [property.0])
    use own <- result.try(annotation(property.1, path))
    use nested <- result.try(collect(property.1, path))
    Ok(list.append(own, nested))
  })
  |> result.map(list.flatten)
}

fn annotation(value: Value, path: List(String)) -> Result(List(Header), Nil) {
  case value {
    Object(fields) -> annotation_fields(fields, path)
    _ -> Ok([])
  }
}

fn annotation_fields(
  fields: Dict(String, Value),
  path: List(String),
) -> Result(List(Header), Nil) {
  case dict.get(fields, "x-mcp-header") {
    Error(_) -> Ok([])
    Ok(Text(name)) ->
      case dict.get(fields, "type"), albedo_http.is_field_name(name) {
        Ok(Text("string")), True
        | Ok(Text("integer")), True
        | Ok(Text("boolean")), True
        -> Ok([#(path, name)])
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn annotation_count(value: Value) -> Int {
  case value {
    Object(fields) -> {
      let own = case dict.has_key(fields, "x-mcp-header") {
        True -> 1
        False -> 0
      }
      own + annotation_count(Array(dict.values(fields)))
    }
    Array(items) ->
      list.fold(items, 0, fn(count, item) { count + annotation_count(item) })
    _ -> 0
  }
}

/// Missing, null, and non-scalar argument values do not emit a header. Scalar
/// conversion follows the argument value, rather than the declared schema type.
pub fn values(
  headers: List(Header),
  arguments: Dynamic,
) -> List(#(String, String)) {
  list.filter_map(headers, fn(header) {
    let scalar =
      decode.one_of(decode.string, or: [
        decode.map(decode.int, int.to_string),
        decode.map(decode.bool, fn(value) {
          case value {
            True -> "true"
            False -> "false"
          }
        }),
      ])
    decode.run(arguments, decode.at(header.0, scalar))
    |> result.map(fn(text) { #("Mcp-Param-" <> header.1, text) })
  })
}
