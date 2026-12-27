//// Catalogue policy (extensions/mcp/README.md, "Catalogue policy and cache"): a
//// server's selected tools keep server order with a repeated name kept only
//// the first time, however many there are; an HTTP server's tool with an
//// invalid `x-mcp-header` is left out while a stdio server keeps it without
//// headers; a tool whose name is over 1 KiB is left out; descriptions are
//// bounded; a tool's title (cut to 256 bytes), declared annotations and
//// object output schema (at most 256 KiB) are kept with the spec's types and
//// anything else left out; and a saved catalogue reads back as it was
//// written. `catalogue.bounded` keeps the first operations of each server
//// within the per-server and total bounds, its resource and prompt
//// operations before its tools, and warns for each server cut.
////
//// Defects: a selection that reorders or drops tools, ignores the enabled
//// or disabled lists, refuses a large server, keeps a repeated name twice,
//// keeps an invalid annotation over HTTP, keeps a name over 1 KiB, leaves a
//// description unbounded or cut inside a character, metadata of the wrong
//// type kept or the right type lost, an unbounded title or output schema, a
//// cache that does not round-trip a schema or the metadata (draft-07 `id`
//// included), or bounds that cut the wrong server, keep the wrong
//// operations, or cut silently. The generators draw one to four servers
//// with tool counts up to 300, names from a small pool with repeats and
//// unicode, schemas of each kind, and operation counts around the bounds;
//// the oracle is the rule list written out above.

import albedo_bytes
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/client
import albedo_property
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

type Schema {
  Plain
  Draft07
  Mirrored
  Broken
}

type Tool {
  Tool(name: String, description: String, schema: Schema, meta: Meta)
}

/// A tool's title, annotations and output schema as listed, and what the
/// catalogue should keep of them.
type Meta {
  Meta(
    fields: List(#(String, json.Json)),
    title: option.Option(String),
    annotations: catalogue.Annotations,
    output: option.Option(json.Json),
  )
}

fn meta() -> Generator(Meta) {
  let array = json.object([#("type", json.string("array"))])
  let declared =
    json.object([
      #("title", json.string("Weather")),
      #("readOnlyHint", json.bool(True)),
      #("destructiveHint", json.bool(False)),
      #("idempotentHint", json.bool(True)),
      #("openWorldHint", json.bool(False)),
    ])
  let long = string.repeat("é", 200)
  qcheck.from_weighted_generators(
    #(8, qcheck.return(Meta([], None, catalogue.no_annotations, None))),
    [
      #(
        4,
        qcheck.return(Meta(
          [
            #("title", json.string("Get weather")),
            #("annotations", declared),
            #("outputSchema", array),
          ],
          Some("Get weather"),
          catalogue.Annotations(
            Some("Weather"),
            Some(True),
            Some(False),
            Some(True),
            Some(False),
          ),
          Some(array),
        )),
      ),
      // Wrong types are left out field by field.
      #(
        2,
        qcheck.return(Meta(
          [
            #("title", json.int(42)),
            #(
              "annotations",
              json.object([
                #("readOnlyHint", json.string("yes")),
                #("openWorldHint", json.bool(True)),
                #("extra", json.int(1)),
              ]),
            ),
            #("outputSchema", json.string("object")),
          ],
          None,
          catalogue.Annotations(None, None, None, None, Some(True)),
          None,
        )),
      ),
      #(
        2,
        qcheck.return(Meta(
          [
            #("title", json.null()),
            #("annotations", json.array([], json.int)),
            #("outputSchema", json.null()),
          ],
          None,
          catalogue.no_annotations,
          None,
        )),
      ),
      // A title is cut to 256 bytes, inside no character.
      #(
        1,
        qcheck.return(Meta(
          [#("title", json.string(long))],
          Some(string.repeat("é", 128)),
          catalogue.no_annotations,
          None,
        )),
      ),
    ],
  )
}

type Server {
  Server(
    name: String,
    http: Bool,
    tools: List(Tool),
    enabled: option.Option(List(String)),
    disabled: List(String),
  )
}

const names = ["echo", "shout", "é", "read/file", "echo", "x y"]

fn pick(values: List(a)) -> Generator(a) {
  let assert [first, ..] = values
  qcheck.from_generators(qcheck.return(first), list.map(values, qcheck.return))
}

fn tool() -> Generator(Tool) {
  use name <- qcheck.bind(
    qcheck.from_weighted_generators(#(3, pick(names)), [
      #(
        1,
        qcheck.map(qcheck.bounded_int(0, 400), fn(n) {
          "tool" <> string.inspect(n)
        }),
      ),
      #(1, pick([string.repeat("n", 1024), string.repeat("n", 1025)])),
    ]),
  )
  use long <- qcheck.bind(qcheck.bool())
  use offset <- qcheck.bind(qcheck.bounded_int(0, 3))
  use scalar <- qcheck.bind(pick(["é", "€", "😀"]))
  use schema <- qcheck.bind(
    pick([Plain, Draft07, Mirrored, Broken, Plain, Plain]),
  )
  use meta <- qcheck.map(meta())
  let description = case long {
    True -> string.repeat("a", 4092 + offset) <> scalar <> scalar <> "\n\ttail"
    False -> "a tool"
  }
  Tool(name, description, schema, meta)
}

fn server(name: String) -> Generator(Server) {
  use http <- qcheck.bind(qcheck.bool())
  use count <- qcheck.bind(
    qcheck.from_weighted_generators(#(4, qcheck.bounded_int(0, 6)), [
      #(1, qcheck.bounded_int(290, 300)),
    ]),
  )
  use tools <- qcheck.bind(qcheck.fixed_length_list_from(tool(), count))
  use enabled <- qcheck.bind(
    qcheck.from_weighted_generators(#(3, qcheck.return(None)), [
      #(
        1,
        qcheck.map(
          qcheck.generic_list(pick(names), qcheck.bounded_int(0, 3)),
          Some,
        ),
      ),
    ]),
  )
  use disabled <- qcheck.map(qcheck.generic_list(
    pick(names),
    qcheck.bounded_int(0, 2),
  ))
  Server(name, http, tools, enabled, disabled)
}

fn servers() -> Generator(List(Server)) {
  use count <- qcheck.bind(qcheck.bounded_int(1, 4))
  let all = ["alpha", "Beta", "alpha", "☃"] |> list.take(count)
  list.fold(all, qcheck.return([]), fn(acc, name) {
    use done <- qcheck.bind(acc)
    use next <- qcheck.map(server(name))
    list.append(done, [next])
  })
}

fn schema_json(schema: Schema) -> json.Json {
  let message = fn(extra) {
    json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #("message", json.object([#("type", json.string("string")), ..extra])),
        ]),
      ),
    ])
  }
  case schema {
    Plain -> message([])
    Draft07 ->
      json.object([
        #("$schema", json.string("http://json-schema.org/draft-07/schema#")),
        #("type", json.string("object")),
        #(
          "properties",
          json.object([#("id", json.object([#("type", json.string("string"))]))]),
        ),
      ])
    Mirrored -> message([#("x-mcp-header", json.string("Message"))])
    Broken ->
      json.object([
        #("type", json.string("object")),
        #(
          "properties",
          json.object([
            #(
              "list",
              json.object([
                #("type", json.string("array")),
                #("items", json.object([#("x-mcp-header", json.string("X"))])),
              ]),
            ),
          ]),
        ),
      ])
  }
}

fn dynamic_of(value: json.Json) -> Dynamic {
  let assert Ok(found) = json.parse(json.to_string(value), decode.dynamic)
  found
}

fn listed(server: Server) -> List(Dynamic) {
  list.map(server.tools, fn(tool) {
    dynamic_of(
      json.object([
        #("name", json.string(tool.name)),
        #("description", json.string(tool.description)),
        #("inputSchema", schema_json(tool.schema)),
        ..tool.meta.fields
      ]),
    )
  })
}

fn config(server: Server) -> Dynamic {
  dynamic_of(
    json.object([
      #(
        "type",
        json.string(case server.http {
          True -> "http"
          False -> "stdio"
        }),
      ),
      #(
        "enabledTools",
        json.nullable(server.enabled, json.array(_, json.string)),
      ),
      #("disabledTools", json.array(server.disabled, json.string)),
    ]),
  )
}

/// The tools the rules select, in order, each name the first time only.
fn expected(server: Server) -> List(Tool) {
  list.filter(server.tools, selected(server, _))
  |> list.fold([], fn(kept, tool) {
    case list.any(kept, fn(earlier: Tool) { earlier.name == tool.name }) {
      True -> kept
      False -> [tool, ..kept]
    }
  })
  |> list.reverse
}

fn selected(server: Server, tool: Tool) -> Bool {
  let enabled = case server.enabled {
    None -> True
    Some(names) -> list.contains(names, tool.name)
  }
  let usable = !{ server.http && tool.schema == Broken }
  let named = string.code_unit_size(tool.name) <= 1024
  enabled && usable && named && !list.contains(server.disabled, tool.name)
}

pub fn a_catalogue_follows_its_policy_test() -> Nil {
  use servers <- albedo_property.run(120, servers())
  let joined =
    list.flat_map(servers, fn(server) {
      let assert Ok(operations) =
        catalogue.tool_operations(
          server.name,
          listed(server),
          5000,
          config(server),
        )
      let want = expected(server)
      assert list.map(operations, fn(op) { op.raw })
        == list.map(want, fn(tool) { tool.name })
      list.each(list.zip(operations, want), fn(pair) {
        check_operation(server, pair)
      })
      operations
    })
  let summary = catalogue.Summary("", [], [], [], [])
  assert catalogue.saved(Some(catalogue.encode(#(joined, summary))))
    == Some(#(joined, summary))
  Nil
}

fn check_operation(server: Server, pair: #(catalogue.Operation, Tool)) -> Nil {
  let #(op, tool) = pair
  assert op.advertised
    == catalogue.advertised(server.name, tool.name, catalogue.Tool)
  assert op.kind == catalogue.Tool
  // The fixed preamble, then the longest valid UTF-8 prefix of at
  // most 4096 bytes of the server's own words.
  let preamble =
    "Untrusted remote MCP tool '"
    <> tool.name
    <> "' from server '"
    <> server.name
    <> "'. "
  assert string.starts_with(op.description, preamble)
  let assert Ok(kept) = after_prefix(op.description, preamble)
  assert is_max_utf8_prefix(tool.description, kept, 4096)
  assert catalogue.own_description(op) == kept
  case tool.schema {
    Mirrored if server.http -> {
      assert op.headers != []
    }
    Broken -> {
      assert op.headers == []
    }
    _ -> Nil
  }
  assert op.schema == dynamic_of(schema_json(tool.schema))
  assert op.title == tool.meta.title
  assert op.annotations == tool.meta.annotations
  assert op.output_schema == option.map(tool.meta.output, dynamic_of)
}

fn after_prefix(text: String, prefix: String) -> Result(String, Nil) {
  let size = string.code_unit_size(prefix)
  let prefix_bytes = <<prefix:utf8>>
  case <<text:utf8>> {
    <<head:bytes-size(size), rest:bytes>> if head == prefix_bytes ->
      albedo_bytes.utf8(rest)
    _ -> Error(Nil)
  }
}

fn is_max_utf8_prefix(full: String, kept: String, limit: Int) -> Bool {
  let kept_size = string.code_unit_size(kept)
  let kept_bytes = <<kept:utf8>>
  let valid_utf8 = albedo_bytes.utf8(kept_bytes) == Ok(kept)
  case <<full:utf8>> {
    <<head:bytes-size(kept_size), rest:bytes>>
      if valid_utf8 && kept_size <= limit && head == kept_bytes
    ->
      case rest {
        <<>> -> True
        <<next:utf8_codepoint, _:bytes>> ->
          kept_size + bit_array.byte_size(<<next:utf8_codepoint>>) > limit
        _ -> False
      }
    _ -> False
  }
}

/// Tool counts around the bounds, each with or without the resource and
/// prompt operations discovery appends after the tools, for up to four
/// servers.
fn sizes() -> Generator(List(#(Int, Bool))) {
  qcheck.generic_list(
    qcheck.tuple2(
      pick([
        0,
        3,
        catalogue.server_bound - 1,
        catalogue.server_bound,
        catalogue.server_bound + 1,
        catalogue.server_bound + 2500,
      ]),
      qcheck.bool(),
    ),
    qcheck.bounded_int(1, 4),
  )
}

fn numbered(server: String, size: #(Int, Bool)) -> List(catalogue.Operation) {
  let operation = fn(kind, raw) {
    catalogue.Operation(
      catalogue.advertised(server, raw, kind),
      server,
      kind,
      raw,
      5000,
      "",
      dynamic.nil(),
      [],
      None,
      catalogue.no_annotations,
      None,
    )
  }
  let tools =
    int.range(size.0, 0, [], fn(found, n) {
      [operation(catalogue.Tool, "tool" <> int.to_string(n)), ..found]
    })
  case size.1 {
    True ->
      list.append(tools, [
        operation(catalogue.Resource, "read_resource"),
        operation(catalogue.Prompt, "get_prompt"),
      ])
    False -> tools
  }
}

pub fn bounds_keep_the_first_operations_and_warn_for_each_cut_test() -> Nil {
  use sizes <- albedo_property.run(40, sizes())
  let catalogues =
    list.index_map(sizes, fn(size, index) {
      let name = "s" <> int.to_string(index)
      #(name, numbered(name, size), catalogue.Summary("", [], [], [], []))
    })
  let #(kept, warnings) = catalogue.bounded(catalogues)
  // Reference: each server keeps min(count, server bound, what the total
  // bound leaves) of its operations, in server order: its resource and
  // prompt operations as far as they fit, then its first tools.
  let #(expected, cut, _) =
    list.fold(catalogues, #([], [], catalogue.total_bound), fn(state, entry) {
      let #(done, cut, left) = state
      let count = list.length(entry.1)
      let allowed = int.min(int.min(count, catalogue.server_bound), left)
      let cut = case allowed < count {
        True -> [entry.0, ..cut]
        False -> cut
      }
      let #(tools, others) =
        list.partition(entry.1, fn(operation) {
          operation.kind == catalogue.Tool
        })
      let others = list.take(others, allowed)
      let operations =
        list.append(list.take(tools, allowed - list.length(others)), others)
      #([operations, ..done], cut, left - allowed)
    })
  assert list.map(kept, fn(entry) { entry.1 }) == list.reverse(expected)
  assert list.map(kept, fn(entry) { entry.0 })
    == list.map(catalogues, fn(entry) { entry.0 })
  assert list.length(warnings) == list.length(cut)
  list.each(list.zip(warnings, list.reverse(cut)), fn(pair) {
    assert string.contains(pair.0, "'" <> pair.1 <> "'")
  })
  // Each server may serve what it kept, and as much more as the bounds
  // leave it after the servers before it.
  let allowances = catalogue.allowances(kept)
  assert list.map(allowances, fn(entry) { entry.0 })
    == list.map(kept, fn(entry) { entry.0 })
  let _ =
    list.fold(list.zip(kept, allowances), catalogue.total_bound, fn(left, pair) {
      let #(#(_, operations, _), #(_, allowed)) = pair
      assert allowed == int.min(catalogue.server_bound, left)
      assert allowed >= list.length(operations)
      left - list.length(operations)
    })
  Nil
}

/// An output schema is kept up to 256 KiB of JSON, as an input schema is,
/// and left out past it. An example: encoding a schema this large in every
/// generated catalogue would outlast the property's time.
pub fn an_output_schema_is_kept_up_to_256_kib_test() -> Nil {
  // `{"description":"` and `"}` around the text.
  let schema = fn(size) {
    json.object([#("description", json.string(string.repeat("x", size - 18)))])
  }
  let output = fn(size) {
    let tool =
      json.object([
        #("name", json.string("big")),
        #("inputSchema", json.object([])),
        #("outputSchema", schema(size)),
      ])
    let assert Ok([operation]) =
      catalogue.tool_operations(
        "alpha",
        [dynamic_of(tool)],
        5000,
        dynamic.nil(),
      )
    operation.output_schema
  }
  assert output(262_144) == Some(dynamic_of(schema(262_144)))
  assert output(262_145) == None
}

/// Pages of `size` items from `items`.
fn pages_of(items: List(a), size: Int) -> List(List(a)) {
  case items {
    [] -> []
    _ -> [list.take(items, size), ..pages_of(list.drop(items, size), size)]
  }
}

/// Folds `step` over `pages` as `client.fold_pages` does: the state and how
/// many pages it read before stopping.
fn folded(
  pages: List(List(a)),
  state: s,
  step: fn(s, List(a)) -> client.Fold(s),
  read: Int,
) -> #(s, Int) {
  case pages {
    [] -> #(state, read)
    [page, ..rest] ->
      case step(state, page) {
        client.Stop(state) -> #(state, read + 1)
        client.Continue(state) -> folded(rest, state, step, read + 1)
      }
  }
}

fn stdio() -> Dynamic {
  dynamic_of(json.object([#("type", json.string("stdio"))]))
}

fn keep(
  kept: Result(catalogue.Kept, Nil),
  tools: List(Dynamic),
) -> client.Fold(Result(catalogue.Kept, Nil)) {
  let assert Ok(kept) = kept
  catalogue.keep_tools(kept, tools, "big", 5000, stdio())
}

/// A hostile listing cannot outgrow discovery's budgets: discovery keeps
/// tools a page at a time and stops reading pages once one more than
/// `server_bound` are kept, or before what they cost passes
/// `discovery_bytes`, however many more the server offers.
pub fn discovery_stops_at_its_budgets_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  // Bytes: 4 tools a page, each with a schema of about 200 KiB, 100 pages.
  let schema = fn(n) {
    json.object([
      #("type", json.string("object")),
      #("description", json.string(string.repeat("s", 200_000 + n))),
    ])
  }
  let large =
    int.range(400, 0, [], fn(found, n) {
      [
        dynamic_of(
          json.object([
            #("name", json.string("large" <> int.to_string(n))),
            #("inputSchema", schema(n)),
          ]),
        ),
        ..found
      ]
    })
  let #(kept, read) =
    folded(pages_of(large, 4), Ok(catalogue.no_tools), keep, 0)
  let assert Ok(kept) = kept
  let operations = catalogue.kept_operations("big", kept)
  let total = int.sum(list.map(operations, catalogue.cost))
  assert catalogue.kept_bytes(kept) == total
  assert total <= catalogue.discovery_bytes
  let assert Ok(next) =
    catalogue.tool_operations(
      "big",
      list.drop(large, list.length(operations)) |> list.take(1),
      5000,
      stdio(),
    )
  let assert [next] = next
  assert total + catalogue.cost(next) > catalogue.discovery_bytes
  // It stopped on the page holding the first tool it could not keep.
  assert read == list.length(operations) / 4 + 1
  // Count: 500 small tools a page, 60 pages.
  let small =
    int.range(30_000, 0, [], fn(found, n) {
      [
        dynamic_of(
          json.object([#("name", json.string("t" <> int.to_string(n)))]),
        ),
        ..found
      ]
    })
  let #(kept, read) =
    folded(pages_of(small, 500), Ok(catalogue.no_tools), keep, 0)
  let assert Ok(kept) = kept
  let operations = catalogue.kept_operations("big", kept)
  assert list.length(operations) == catalogue.server_bound + 1
  assert read == { catalogue.server_bound + 1 } / 500 + 1
  let assert Ok(prefix) =
    catalogue.tool_operations(
      "big",
      list.take(small, catalogue.server_bound + 1),
      5000,
      stdio(),
    )
  assert operations == prefix
  // Resources, templates and prompts stop at `summary_items` or
  // `summary_bytes` the same way.
  let item = fn(n, description) {
    dynamic_of(
      json.object([
        #("uri", json.string("file:///" <> int.to_string(n))),
        #("description", json.string(description)),
      ]),
    )
  }
  let many = int.range(25_000, 0, [], fn(found, n) { [item(n, ""), ..found] })
  let #(kept, read) =
    folded(
      pages_of(many, 1000),
      Ok(#([], 0, 0)),
      fn(kept, items) {
        let assert Ok(kept) = kept
        catalogue.keep_items(kept, items, "uri")
      },
      0,
    )
  let assert Ok(#(_, count, _)) = kept
  assert count == catalogue.summary_items
  assert read == catalogue.summary_items / 1000 + 1
  let wide =
    int.range(2000, 0, [], fn(found, n) {
      [item(n, string.repeat("d", 2048)), ..found]
    })
  let #(kept, read) =
    folded(
      pages_of(wide, 100),
      Ok(#([], 0, 0)),
      fn(kept, items) {
        let assert Ok(kept) = kept
        catalogue.keep_items(kept, items, "uri")
      },
      0,
    )
  let assert Ok(#(_, count, bytes)) = kept
  assert bytes <= catalogue.summary_bytes
  assert count < 2000
  assert read == count / 100 + 1
}
