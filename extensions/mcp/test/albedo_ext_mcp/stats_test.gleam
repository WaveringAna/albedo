//// The names `GET /stats` reports MCP tools by. Catches a recorded name left
//// in its advertised form, a tool whose two hashes are reported apart, a
//// name given to the wrong server's tool when two share a spelling, and a
//// name that is no saved tool renamed anyway.

import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/host/stats
import gleam/dynamic
import gleam/list
import gleam/option.{None}

fn tool(server: String, raw: String) -> catalogue.Operation {
  catalogue.Operation(
    advertised: catalogue.advertised(server, raw, catalogue.Tool),
    server:,
    kind: catalogue.Tool,
    raw:,
    timeout: 60_000,
    description: "",
    schema: dynamic.nil(),
    headers: [],
    title: None,
    annotations: catalogue.no_annotations,
    output_schema: None,
  )
}

pub fn recorded_names_read_as_server_and_tool_test() -> Nil {
  let operations = [
    tool("web-extract", "web_search"),
    tool("notion", "notion-get-self"),
    // Two servers whose names spell the same advertised prefix.
    tool("a.b", "go"),
    tool("a_b", "go"),
  ]
  let advertised = list.map(operations, fn(operation) { operation.advertised })
  let assert [search, notion, ab_dot, ab_under] = advertised
  // The same tool advertised by a server whose name was spelled otherwise.
  let renamed =
    catalogue.advertised("web_extract", "web_search", catalogue.Tool)
  assert renamed != search
  let names =
    stats.call_names(operations, [
      search,
      renamed,
      notion,
      ab_dot,
      ab_under,
      catalogue.advertised("a-b", "go", catalogue.Tool),
      "python",
      "mcp__albedo__web_search_placeholder",
    ])
  assert names
    == [
      #(search, "web-extract/web_search"),
      #(renamed, "web-extract/web_search"),
      #(notion, "notion/notion-get-self"),
      #(ab_dot, "a.b/go"),
      #(ab_under, "a_b/go"),
    ]
}
