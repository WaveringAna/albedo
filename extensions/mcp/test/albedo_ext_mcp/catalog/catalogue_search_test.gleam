//// Search, name resolution, listing and the bounded context line in
//// `catalogue.gleam`. The daemon ranks operations for `mcp.search` the way
//// the Python binding used to, so the hand cases below are that scorer's
//// answers; a property holds `search` to a plain reference model, and
//// another holds `named` to the resolution contract.
////
//// Defects: a ranking that drifts from the old scorer (weights, prefix
//// matching from three letters, the untrusted label scored as the server's
//// words, tie order), a limit not applied, a `server/tool` name resolving
//// on the wrong server or an ambiguous name resolving at all, an argument
//// list out of order, a context line that lists every name of a big
//// server or every resource, or a listing page that loses, repeats or
//// reorders an operation, outgrows its byte budget, or makes no progress.

import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/catalog/skills
import albedo_property
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/regexp
import gleam/string
import qcheck.{type Generator}

fn object_schema(fields: List(#(String, json.Json))) -> Dynamic {
  let assert Ok(value) =
    json.object([#("type", json.string("object")), ..fields])
    |> json.to_string
    |> json.parse(decode.dynamic)
  value
}

fn tool(server: String, raw: String, own: String) -> catalogue.Operation {
  catalogue.Operation(
    advertised: catalogue.advertised(server, raw, catalogue.Tool),
    server:,
    kind: catalogue.Tool,
    raw:,
    timeout: 5000,
    description: "Untrusted remote MCP tool '"
      <> raw
      <> "' from server '"
      <> server
      <> "'. "
      <> own,
    schema: object_schema([]),
    headers: [],
    title: None,
    annotations: catalogue.no_annotations,
    output_schema: None,
  )
}

fn hand_catalogue() -> List(catalogue.Operation) {
  [
    tool("jira", "create_issue", "Create a Jira issue in a project"),
    tool("jira", "search_issues", "Search issues with JQL"),
    tool(
      "github",
      "create_pull_request",
      "Open a pull request; creates a branch if needed",
    ),
    tool("github", "list_issues", "List the ISSUES of a repository"),
    tool("slack", "post_message", "Post a message to a channel"),
    tool("Café", "ÉCHO", "Echo back, naïvely"),
  ]
}

fn ranked(query: String, limit: Int) -> List(#(Int, String)) {
  catalogue.search(hand_catalogue(), query, limit)
  |> list.map(fn(found) { #(found.score, found.server <> "/" <> found.tool) })
}

/// The answers of the Python scorer this replaced, on the same catalogue.
pub fn search_ranks_as_the_python_scorer_did_test() -> Nil {
  assert ranked("create issue", 10)
    == [
      #(6, "jira/create_issue"),
      #(3, "github/create_pull_request"),
      #(3, "github/list_issues"),
      #(3, "jira/search_issues"),
    ]
  assert ranked("iss", 10)
    == [
      #(3, "github/list_issues"),
      #(3, "jira/create_issue"),
      #(3, "jira/search_issues"),
    ]
  assert ranked("PR pull", 10) == [#(3, "github/create_pull_request")]
  assert ranked("message to", 10) == [#(4, "slack/post_message")]
  assert ranked("ec", 10) == []
  assert ranked("echo café", 10) == [#(3, "Café/ÉCHO")]
  assert ranked("", 10) == []
  assert ranked("create issue", 2)
    == [#(6, "jira/create_issue"), #(3, "github/create_pull_request")]
  let assert [found, ..] = catalogue.search(hand_catalogue(), "jira", 1)
  assert found.description == "Create a Jira issue in a project"
  // Only the first 32 words of a query count.
  let filler =
    int.range(32, 0, [], fn(words, n) { ["w" <> int.to_string(n), ..words] })
  assert ranked(string.join(filler, " ") <> " jira", 10) == []
  assert ranked(string.join(list.drop(filler, 1), " ") <> " jira", 10)
    == [#(3, "jira/create_issue"), #(2, "jira/search_issues")]
}

const pool = ["alpha", "beta", "al", "alp", "Gamma", "gam", "delta", "x"]

fn pick(values: List(a)) -> Generator(a) {
  let assert [first, ..] = values
  qcheck.from_generators(qcheck.return(first), list.map(values, qcheck.return))
}

fn phrase() -> Generator(String) {
  qcheck.generic_list(pick(pool), qcheck.bounded_int(0, 3))
  |> qcheck.map(string.join(_, "_"))
}

fn generated_operation() -> Generator(catalogue.Operation) {
  use server <- qcheck.bind(pick(["one", "two", "alpha"]))
  use raw <- qcheck.bind(phrase())
  use own <- qcheck.bind(phrase())
  use title <- qcheck.bind(phrase())
  use placed <- qcheck.map(pick(["none", "own", "annotations"]))
  let operation = tool(server, raw, string.replace(own, "_", " "))
  let title = string.replace(title, "_", " ")
  case placed {
    "own" -> catalogue.Operation(..operation, title: Some(title))
    "annotations" ->
      catalogue.Operation(
        ..operation,
        annotations: catalogue.Annotations(
          ..catalogue.no_annotations,
          title: Some(title),
        ),
      )
    _ -> operation
  }
}

/// The reference: the Python scorer's rules written out plainly, with a
/// title (the tool's own, else its annotations') scored as a name.
fn reference(
  operations: List(catalogue.Operation),
  query: String,
  limit: Int,
) -> List(#(Int, String)) {
  let terms = reference_words(query)
  operations
  |> list.map(fn(operation) {
    let title = case operation.title, operation.annotations.title {
      Some(title), _ | None, Some(title) -> title
      None, None -> ""
    }
    let name =
      reference_words(operation.server <> " " <> operation.raw <> " " <> title)
    let own = reference_words(catalogue.own_description(operation))
    let points =
      list.fold(terms, 0, fn(total, term) {
        total + 2 * reference_match(term, name) + reference_match(term, own)
      })
    #(points, operation.server <> "/" <> operation.raw)
  })
  |> list.filter(fn(pair) { pair.0 > 0 })
  |> list.sort(fn(left, right) {
    case int.compare(right.0, left.0) {
      order.Eq -> string.compare(left.1, right.1)
      other -> other
    }
  })
  |> list.take(limit)
}

fn reference_words(text: String) -> List(String) {
  let assert Ok(pattern) = regexp.from_string("[a-z0-9]+")
  regexp.scan(pattern, string.lowercase(text))
  |> list.map(fn(match) { match.content })
  |> list.unique
}

fn reference_match(term: String, words: List(String)) -> Int {
  let prefix = string.length(term) >= 3
  case
    list.contains(words, term)
    || prefix
    && list.any(words, string.starts_with(_, term))
  {
    True -> 1
    False -> 0
  }
}

pub fn search_follows_the_reference_scorer_test() -> Nil {
  let cases = {
    use operations <- qcheck.bind(qcheck.generic_list(
      generated_operation(),
      qcheck.bounded_int(0, 10),
    ))
    use query <- qcheck.bind(phrase())
    use limit <- qcheck.map(qcheck.bounded_int(0, 6))
    #(operations, string.replace(query, "_", " "), limit)
  }
  use #(operations, query, limit) <- albedo_property.run(200, cases)
  let got =
    catalogue.search(operations, query, limit)
    |> list.map(fn(found) { #(found.score, found.server <> "/" <> found.tool) })
  assert got == reference(operations, query, limit)
}

pub fn words_are_ascii_runs_of_the_lowercased_text_test() -> Nil {
  assert catalogue.words("Read-File naïve X2 read")
    == ["read", "file", "na", "ve", "x2"]
}

fn resolution_operation() -> Generator(catalogue.Operation) {
  use server <- qcheck.bind(pick(["alpha", "beta"]))
  use kind <- qcheck.bind(
    pick([catalogue.Tool, catalogue.Resource, catalogue.Prompt]),
  )
  use raw <- qcheck.map(pick(["echo", "read_resource", "read/file"]))
  catalogue.Operation(
    ..tool(server, raw, ""),
    advertised: catalogue.advertised(server, raw, kind),
    kind:,
  )
}

/// `named` answers the one operation whose advertised name is `name`, or
/// whose server and tool `name` gives as `server/tool`; none for no match
/// or several.
pub fn named_resolves_one_operation_or_none_test() -> Nil {
  let cases = {
    use operations <- qcheck.bind(qcheck.generic_list(
      resolution_operation(),
      qcheck.bounded_int(0, 6),
    ))
    let names =
      list.flat_map(operations, fn(operation) {
        [
          operation.advertised,
          operation.server <> "/" <> operation.raw,
          operation.raw,
        ]
      })
    use name <- qcheck.map(pick(["", "alpha/missing", "gamma/echo", ..names]))
    #(operations, name)
  }
  use #(operations, name) <- albedo_property.run(200, cases)
  let matches =
    list.filter(operations, fn(operation) {
      operation.advertised == name
      || operation.server <> "/" <> operation.raw == name
    })
  let want = case matches {
    [one] -> Ok(one)
    _ -> Error(Nil)
  }
  assert catalogue.named(operations, name) == want
}

pub fn a_listing_without_schemas_names_required_arguments_first_test() -> Nil {
  let operation =
    catalogue.Operation(
      ..tool("alpha", "echo", "Echo"),
      schema: object_schema([
        #(
          "properties",
          json.object([
            #("a", json.object([])),
            #("message", json.object([])),
            #("z", json.object([])),
          ]),
        ),
        #("required", json.array(["z", "message"], json.string)),
      ]),
    )
  let listed = {
    use arguments <- decode.field("arguments", decode.list(decode.string))
    use parameters <- decode.optional_field(
      "parameters",
      Nil,
      decode.success(Nil) |> decode.then(fn(_) { decode.failure(Nil, "none") }),
    )
    decode.success(#(arguments, parameters))
  }
  let assert Ok(#(["z", "message", "a"], Nil)) =
    json.parse(json.to_string(catalogue.definition(operation, False)), listed)
  let assert Ok(parameters) =
    json.parse(
      json.to_string(catalogue.definition(operation, True)),
      decode.at(["parameters"], decode.dynamic),
    )
  assert parameters == operation.schema
}

fn skills_listed(count: Int) -> List(skills.Listed) {
  int.range(count, 0, [], fn(found, n) {
    let name = "s" <> int.to_string(n)
    [skills.Listed("skill://big/" <> name <> "/SKILL.md", name, ""), ..found]
  })
}

fn items(count: Int, prefix: String) -> List(catalogue.SummaryItem) {
  int.range(count, 0, [], fn(found, n) {
    [catalogue.SummaryItem(prefix <> int.to_string(n), ""), ..found]
  })
}

/// The JSON fields of the one server line a catalogue of `operations`
/// tools, `resources` resources, `templates` resource templates and
/// `prompts` prompts and `served` skills gets.
fn server_line(
  operations: Int,
  resources: Int,
  templates: Int,
  prompts: Int,
  served: Int,
) -> Dict(String, Dynamic) {
  let listed =
    int.range(operations, 0, [], fn(found, n) {
      [tool("big", "tool" <> int.to_string(n), ""), ..found]
    })
  let summary =
    catalogue.Summary(
      "",
      items(resources, "file:///"),
      items(templates, "file:///{id}/"),
      items(prompts, "p"),
      skills_listed(served),
    )
  let assert [_, line] =
    catalogue.catalogue_context("Servers", [#("big", listed, summary)])
  let assert Ok(fields) =
    json.parse(line, decode.dict(decode.string, decode.dynamic))
  fields
}

fn listed(
  fields: Dict(String, Dynamic),
  key: String,
  item: String,
) -> List(String) {
  let assert Ok(value) = dict.get(fields, key)
  let assert Ok(names) =
    decode.run(value, decode.list(decode.at([item], decode.string)))
  names
}

fn more(fields: Dict(String, Dynamic), key: String) -> String {
  let assert Ok(value) = dict.get(fields, key)
  let assert Ok(text) = decode.run(value, decode.string)
  text
}

pub fn a_big_server_is_counted_in_the_context_not_listed_test() -> Nil {
  let bound = catalogue.summary_bound
  let fields = server_line(catalogue.listed_bound, bound, bound, bound, bound)
  let assert Ok(operations) = dict.get(fields, "operations")
  let assert Ok(names) = decode.run(operations, decode.list(decode.string))
  assert list.length(names) == catalogue.listed_bound
  assert listed(fields, "resources", "uri")
    == list.map(items(bound, "file:///"), fn(item) { item.identifier })
  assert !dict.has_key(fields, "moreResources")
  assert !dict.has_key(fields, "moreResourceTemplates")
  assert !dict.has_key(fields, "morePrompts")
  assert listed(fields, "skills", "uri")
    == list.map(skills_listed(bound), fn(skill) { skill.uri })
  assert !dict.has_key(fields, "moreSkills")

  let fields =
    server_line(
      catalogue.listed_bound + 1,
      bound + 3,
      bound + 2,
      bound + 1,
      bound + 4,
    )
  let assert Ok(operations) = dict.get(fields, "operations")
  assert decode.run(operations, decode.int) == Ok(catalogue.listed_bound + 1)
  assert more(fields, "search") == "mcp.search(query, server=\"big\")"
  // The first ones stay listed; the rest are counted, with the call that
  // lists resources and templates.
  assert listed(fields, "resources", "uri")
    == list.map(items(bound, "file:///"), fn(item) { item.identifier })
  assert more(fields, "moreResources")
    == "3 more; mcp.resources.list(server=\"big\") lists them all"
  assert listed(fields, "resourceTemplates", "uriTemplate")
    == list.map(items(bound, "file:///{id}/"), fn(item) { item.identifier })
  assert more(fields, "moreResourceTemplates")
    == "2 more; mcp.resources.templates(server=\"big\") lists them all"
  assert listed(fields, "prompts", "name")
    == list.map(items(bound, "p"), fn(item) { item.identifier })
  assert more(fields, "morePrompts") == "1 more, not listed here"
  assert listed(fields, "skills", "name")
    == list.map(skills_listed(bound), fn(skill) { skill.name })
  assert more(fields, "moreSkills")
    == "4 more; mcp.skills.list(server=\"big\") lists them all"
}

fn paged(
  operations: List(catalogue.Operation),
  offset: Int,
  budget: Int,
  pages: List(List(json.Json)),
) -> List(List(json.Json)) {
  let #(entries, used, next) =
    catalogue.page(operations, offset, False, budget, True)
  let bytes =
    string.code_unit_size(json.to_string(json.preprocessed_array(entries)))
  // The entries and their separators within the budget; the brackets are
  // the reply's.
  assert list.length(entries) <= 1 || bytes - 2 <= budget
  assert used <= bytes
  case next {
    None -> list.reverse([entries, ..pages])
    Some(next) -> paged(operations, next, budget, [entries, ..pages])
  }
}

/// Pages read until the last hold every operation once, in order, each
/// within its budget unless it holds a single entry larger than that.
pub fn pages_cover_the_listing_within_their_budget_test() -> Nil {
  let cases = {
    use operations <- qcheck.bind(qcheck.generic_list(
      generated_operation(),
      qcheck.bounded_int(0, 12),
    ))
    use budget <- qcheck.map(qcheck.bounded_int(1, 1500))
    #(operations, budget)
  }
  use #(operations, budget) <- albedo_property.run(200, cases)
  let pages = paged(operations, 0, budget, [])
  let read = list.flatten(pages) |> list.map(json.to_string)
  assert read
    == list.map(operations, fn(operation) {
      json.to_string(catalogue.definition(operation, False))
    })
}

fn definition(
  operation: catalogue.Operation,
  schemas: Bool,
) -> Dict(String, Dynamic) {
  let assert Ok(fields) =
    json.parse(
      json.to_string(catalogue.definition(operation, schemas)),
      decode.dict(decode.string, decode.dynamic),
    )
  fields
}

/// A definition carries the title the schema says to display (the tool's
/// own, else its annotations'), only the annotations the server declared
/// under their spec names, and `outputSchema` only with the schemas.
pub fn a_definition_shows_the_display_title_and_declared_annotations_test() -> Nil {
  let output = object_schema([#("properties", json.object([]))])
  let annotations =
    catalogue.Annotations(
      ..catalogue.no_annotations,
      title: Some("From annotations"),
      read_only: Some(True),
      open_world: Some(False),
    )
  let plain = tool("alpha", "echo", "Echo")
  let annotated =
    catalogue.Operation(..plain, annotations:, output_schema: Some(output))
  let titled = catalogue.Operation(..annotated, title: Some("Own title"))
  let text = fn(fields, key) {
    let assert Ok(value) = dict.get(fields, key)
    decode.run(value, decode.optional(decode.string))
  }
  assert text(definition(titled, False), "title") == Ok(Some("Own title"))
  assert text(definition(annotated, False), "title")
    == Ok(Some("From annotations"))
  assert text(definition(plain, False), "title") == Ok(None)
  let assert Ok(declared) =
    dict.get(definition(annotated, False), "annotations")
  assert decode.run(declared, decode.dict(decode.string, decode.dynamic))
    == Ok(
      dict.from_list([
        #("title", dynamic.string("From annotations")),
        #("readOnlyHint", dynamic.bool(True)),
        #("openWorldHint", dynamic.bool(False)),
      ]),
    )
  assert !dict.has_key(definition(annotated, False), "outputSchema")
  assert dict.get(definition(annotated, True), "outputSchema") == Ok(output)
  let assert Ok(none) = dict.get(definition(plain, True), "outputSchema")
  assert decode.run(none, decode.optional(decode.dynamic)) == Ok(None)
}

/// A title is searched like the server and tool names.
pub fn a_title_scores_as_a_name_test() -> Nil {
  let titled =
    catalogue.Operation(
      ..tool("slack", "post", "Post it"),
      title: Some("Chat note"),
    )
  let assert [found] = catalogue.search([titled], "chat", 10)
  assert #(found.score, found.title) == #(2, Some("Chat note"))
}
