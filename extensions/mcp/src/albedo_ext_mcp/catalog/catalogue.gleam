//// MCP catalogue policy and the versioned external-term cache. The
//// connection lifecycle owns clients; operations remain typed inside the
//// runtime.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_bytes/term
import albedo_bytes/term_codec
import albedo_env/log
import albedo_ext_mcp/catalog/skills
import albedo_ext_mcp/client
import albedo_ext_mcp/protocol/param_headers
import albedo_model as types
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order}
import gleam/regexp.{type Regexp}
import gleam/result
import gleam/set
import gleam/string

pub type Kind {
  Tool
  Resource
  Prompt
}

pub type Operation {
  Operation(
    advertised: String,
    server: String,
    kind: Kind,
    raw: String,
    timeout: Int,
    description: String,
    schema: Dynamic,
    headers: List(param_headers.Header),
    /// The tool's own `title`, for display.
    title: Option(String),
    annotations: Annotations,
    /// The tool's `outputSchema`: what its `structuredContent` should match.
    output_schema: Option(Dynamic),
  )
}

/// A tool's `annotations` as its server declared them, each None when left
/// out. They are hints from an untrusted server, never guarantees
/// (server/tools#tool), so nothing here decides anything by them.
pub type Annotations {
  Annotations(
    title: Option(String),
    read_only: Option(Bool),
    destructive: Option(Bool),
    idempotent: Option(Bool),
    open_world: Option(Bool),
  )
}

pub const no_annotations = Annotations(None, None, None, None, None)

pub type SummaryItem {
  SummaryItem(identifier: String, description: String)
}

pub type Summary {
  Summary(
    description: String,
    resources: List(SummaryItem),
    resource_templates: List(SummaryItem),
    prompts: List(SummaryItem),
    /// The Agent Skills the server serves (SEP-2640), by `SKILL.md` URI.
    skills: List(skills.Listed),
  )
}

/// Why discovery failed when the server listed something albedo cannot use.
const malformed = client.Invalid("the MCP server listed a malformed catalogue")

/// Required lists fail discovery with the client's failure, so a list refused
/// for want of a sign-in says so. Templates and prompts remain optional, even
/// when their capability was advertised and listing them fails, unless the
/// server refused them for want of a sign-in. Each list is read a page at a
/// time and kept within its budget (`keep_tools`, `summary_bytes`), so no
/// listing is held whole.
pub fn discover(
  name: String,
  connection: client.Client,
  timeout: Int,
  config: Dynamic,
) -> Result(#(List(Operation), Summary), client.Failure) {
  let capabilities =
    decode.run(
      client.capabilities(connection),
      decode.dict(decode.string, decode.dynamic),
    )
    |> result.unwrap(dict.new())
  use operations <- result.try(case dict.has_key(capabilities, "tools") {
    True -> discovered_tools(name, connection, timeout, config)
    False -> Ok([])
  })
  use resources <- result.try(case dict.has_key(capabilities, "resources") {
    True ->
      item_pages(connection, "resources/list", "resources", "uri", timeout)
      |> result.map(result.replace_error(_, malformed))
      |> result.flatten
    False -> Ok([])
  })
  use templates <- result.try(case dict.has_key(capabilities, "resources") {
    True ->
      item_pages(
        connection,
        "resources/templates/list",
        "resourceTemplates",
        "uriTemplate",
        timeout,
      )
      |> optional
    False -> Ok([])
  })
  use prompts <- result.try(case dict.has_key(capabilities, "prompts") {
    True ->
      item_pages(connection, "prompts/list", "prompts", "name", timeout)
      |> optional
    False -> Ok([])
  })
  use served_skills <- result.try(
    skills.discover(connection, timeout) |> result.map(Ok) |> optional,
  )
  let operations = case dict.has_key(capabilities, "resources") {
    True -> list.append(operations, [resource_operation(name, timeout)])
    False -> operations
  }
  let operations = case prompts {
    [] -> operations
    _ -> list.append(operations, [prompt_operation(name, timeout)])
  }
  Ok(#(
    operations,
    Summary(
      describe(client.description(connection)),
      resources,
      templates,
      prompts,
      served_skills,
    ),
  ))
}

/// An optional list's items: none when listing it failed, unless the server
/// refused it for want of a sign-in.
fn optional(
  listed: Result(Result(List(item), Nil), client.Failure),
) -> Result(List(item), client.Failure) {
  case listed {
    Error(client.Unauthorized(_) as refused) -> Error(refused)
    Error(_) -> Ok([])
    Ok(items) -> result.replace_error(items, malformed)
  }
}

fn discovered_tools(
  name: String,
  connection: client.Client,
  timeout: Int,
  config: Dynamic,
) -> Result(List(Operation), client.Failure) {
  let kept =
    client.fold_pages(
      connection,
      "tools/list",
      "tools",
      timeout,
      Ok(no_tools),
      fn(kept, tools) {
        case kept {
          Ok(kept) -> keep_tools(kept, tools, name, timeout, config)
          Error(Nil) -> client.Stop(Error(Nil))
        }
      },
    )
  case kept {
    Ok(Ok(kept)) -> Ok(kept_operations(name, kept))
    Ok(Error(Nil)) -> Error(malformed)
    Error(failure) -> Error(failure)
  }
}

/// The most resources, templates or prompts discovery keeps of each kind,
/// and the most bytes of them; it stops listing them there. A server line
/// names only the first `summary_bound`.
pub const summary_items = 10_000

pub const summary_bytes = 1_048_576

/// A list's items as summaries, read a page at a time within
/// `summary_items` and `summary_bytes`. Error inside when an item is not an
/// object; the failure outside when the listing does.
fn item_pages(
  connection: client.Client,
  method: String,
  key: String,
  identifier: String,
  timeout: Int,
) -> Result(Result(List(SummaryItem), Nil), client.Failure) {
  use kept <- result.map(
    client.fold_pages(
      connection,
      method,
      key,
      timeout,
      Ok(#([], 0, 0)),
      fn(kept, items) {
        case kept {
          Ok(kept) -> keep_items(kept, items, identifier)
          Error(Nil) -> client.Stop(Error(Nil))
        }
      },
    ),
  )
  result.map(kept, fn(kept) { list.reverse(kept.0) })
}

/// Keeps a page of `items` as summaries, newest first with their count and
/// bytes, stopping at `summary_items` or before `summary_bytes`.
@internal
pub fn keep_items(
  kept: #(List(SummaryItem), Int, Int),
  items: List(Dynamic),
  identifier: String,
) -> client.Fold(Result(#(List(SummaryItem), Int, Int), Nil)) {
  let #(found, count, bytes) = kept
  case items {
    [] -> client.Continue(Ok(kept))
    [item, ..rest] ->
      case summary(item, identifier) {
        Error(Nil) -> client.Stop(Error(Nil))
        Ok(item) -> {
          let bytes =
            bytes
            + string.code_unit_size(item.identifier)
            + string.code_unit_size(item.description)
          case count >= summary_items || bytes > summary_bytes {
            True -> client.Stop(Ok(kept))
            False ->
              keep_items(#([item, ..found], count + 1, bytes), rest, identifier)
          }
        }
      }
  }
}

fn summary(item: Dynamic, key: String) -> Result(SummaryItem, Nil) {
  let lenient_string = decode.one_of(decode.string, [decode.success("")])
  let decoder = {
    use _ <- decode.then(decode.dict(decode.string, decode.dynamic))
    use identifier <- decode.optional_field(key, "", lenient_string)
    use description <- decode.optional_field("description", "", lenient_string)
    decode.success(SummaryItem(
      scalars.take_bytes(identifier, 2048),
      scalars.take_bytes(description, 2048),
    ))
  }
  decode.run(item, decoder) |> result.replace_error(Nil)
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

fn is_object(value: Dynamic) -> Bool {
  decode.run(value, decode.dict(decode.string, decode.dynamic)) |> result.is_ok
}

fn allowed(name: String, config: Dynamic) -> Bool {
  let disabled =
    decode.run(config, decode.at(["disabledTools"], decode.list(decode.string)))
    |> result.unwrap([])
  let selected = case
    decode.run(
      config,
      decode.at(["enabledTools"], decode.optional(decode.list(decode.string))),
    )
  {
    Ok(Some(names)) -> list.contains(names, name)
    Ok(None) -> True
    Error(_) ->
      decode.run(config, decode.at(["enabledTools"], decode.dynamic))
      |> result.is_error
  }
  selected && !list.contains(disabled, name)
}

/// The operations a server's listed `tools` become under `config`: the
/// selected ones in server order, a repeated name kept only the first time,
/// with an HTTP server's tools whose `x-mcp-header` annotations are invalid
/// left out. Error when a tool is not an object. Public so its policy can be
/// checked without a connection.
pub fn tool_operations(
  name: String,
  tools: List(Dynamic),
  timeout: Int,
  config: Dynamic,
) -> Result(List(Operation), Nil) {
  use kept <- result.map(
    list.try_fold(tools, [], fn(kept, tool) {
      use found <- result.map(tool_operation(name, tool, timeout, config))
      case found {
        Some(operation) -> [operation, ..kept]
        None -> kept
      }
    }),
  )
  distinct(name, list.reverse(kept))
}

/// One listed tool as an operation under `config`, None when the rules
/// leave it out. Error when it is not an object.
fn tool_operation(
  name: String,
  tool: Dynamic,
  timeout: Int,
  config: Dynamic,
) -> Result(Option(Operation), Nil) {
  use fields <- result.try(
    decode.run(tool, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(Nil),
  )
  let raw_name =
    dict.get(fields, "name")
    |> result.try(fn(v) {
      decode.run(v, decode.string) |> result.replace_error(Nil)
    })
  let raw_text = result.unwrap(raw_name, "")
  use <- bool.guard(when: !allowed(raw_text, config), return: Ok(None))
  use <- bool.lazy_guard(
    when: string.code_unit_size(raw_text) > tool_name_bytes,
    return: fn() {
      long_tool_name(name)
      Ok(None)
    },
  )
  let schema = dict.get(fields, "inputSchema") |> result.unwrap(object([]))
  let headers = param_headers.parse(schema)
  case is_http(config), headers {
    True, Error(Nil) -> {
      invalid_annotation(name, raw_text)
      Ok(None)
    }
    _, _ -> {
      use raw <- result.map(raw_name)
      let own_description =
        decode.run(tool, decode.at(["description"], decode.string))
        |> result.unwrap("")
      let description =
        "Untrusted remote MCP tool '"
        <> raw
        <> "' from server '"
        <> name
        <> "'. "
        <> scalars.take_bytes(own_description, 4096)
      let operation =
        operation(
          name,
          Tool,
          raw,
          timeout,
          description,
          safe_schema(schema),
          result.unwrap(headers, []),
        )
      Some(
        Operation(
          ..operation,
          title: decode.run(tool, decode.at(["title"], decode.string))
            |> result.map(scalars.take_bytes(_, title_bytes))
            |> option.from_result,
          annotations: annotations(tool),
          output_schema: output_schema(name, raw, tool),
        ),
      )
    }
  }
}

/// Whether a server's definition is Streamable HTTP, configured or an
/// editor's.
pub fn is_http(config: Dynamic) -> Bool {
  case decode.run(config, decode.at(["type"], decode.string)) {
    Ok("http") | Ok("editor_http") -> True
    _ -> False
  }
}

/// The most memory one server's kept tools may cost (`cost`). Discovery
/// stops listing tools there, so a hostile listing cannot exhaust memory
/// before the bounds apply.
pub const discovery_bytes = 16_777_216

/// What keeping `operation` costs, an over-estimate of its memory: its
/// definition as JSON, which counts the text kept off the heap, and its
/// words on the heap, 8 bytes each on the 64-bit systems albedo runs on.
/// A schema of small objects takes about 7 times its JSON on the heap.
@internal
pub fn cost(operation: Operation) -> Int {
  string.code_unit_size(json.to_string(definition(operation, True)))
  + term.heap_words(operation)
  * 8
}

/// The tools discovery has kept so far, newest first, with their count and
/// what they cost.
pub opaque type Kept {
  Kept(operations: List(Operation), count: Int, bytes: Int)
}

pub const no_tools = Kept([], 0, 0)

/// Keeps a page of listed `tools` under `config`, stopping once one more
/// than `server_bound` are kept, so the bounds can tell there were more, or
/// before what they cost passes `discovery_bytes`. Error when a tool is not
/// an object.
@internal
pub fn keep_tools(
  kept: Kept,
  tools: List(Dynamic),
  name: String,
  timeout: Int,
  config: Dynamic,
) -> client.Fold(Result(Kept, Nil)) {
  case tools {
    [] -> client.Continue(Ok(kept))
    [tool, ..rest] ->
      case tool_operation(name, tool, timeout, config) {
        Error(Nil) -> client.Stop(Error(Nil))
        Ok(None) -> keep_tools(kept, rest, name, timeout, config)
        Ok(Some(operation)) ->
          case keep(kept, operation, name) {
            client.Continue(kept) ->
              keep_tools(kept, rest, name, timeout, config)
            client.Stop(kept) -> client.Stop(Ok(kept))
          }
      }
  }
}

/// `kept` with `operation` and its cost, stopping before what they cost
/// passes `discovery_bytes` or once one more than `server_bound` are kept.
fn keep(kept: Kept, operation: Operation, name: String) -> client.Fold(Kept) {
  let bytes = kept.bytes + cost(operation)
  use <- bool.lazy_guard(when: bytes > discovery_bytes, return: fn() {
    too_large(name)
    client.Stop(kept)
  })
  let kept = Kept([operation, ..kept.operations], kept.count + 1, bytes)
  use <- bool.guard(when: kept.count > server_bound, return: client.Stop(kept))
  client.Continue(kept)
}

/// The operations `kept`, in server order, each name the first time only.
@internal
pub fn kept_operations(name: String, kept: Kept) -> List(Operation) {
  distinct(name, list.reverse(kept.operations))
}

/// What the operations `kept` cost.
@internal
pub fn kept_bytes(kept: Kept) -> Int {
  kept.bytes
}

fn too_large(server: String) -> Nil {
  log.warning(
    "MCP server "
    <> server
    <> ": its tools pass the 16 MiB a server's tools may take, and the rest are left out",
  )
}

/// `operations` with each tool after the first of its name left out, and
/// one warning in the log when any was.
fn distinct(server: String, operations: List(Operation)) -> List(Operation) {
  let #(kept, _, repeats) =
    list.fold(operations, #([], set.new(), 0), fn(state, operation) {
      let #(kept, seen, repeats) = state
      case set.contains(seen, operation.raw) {
        True -> #(kept, seen, repeats + 1)
        False -> #(
          [operation, ..kept],
          set.insert(seen, operation.raw),
          repeats,
        )
      }
    })
  case repeats {
    0 -> Nil
    _ -> repeated_tools(server, repeats)
  }
  list.reverse(kept)
}

fn operation(
  server: String,
  kind: Kind,
  raw: String,
  timeout: Int,
  description: String,
  schema: Dynamic,
  headers: List(param_headers.Header),
) -> Operation {
  Operation(
    advertised(server, raw, kind),
    server,
    kind,
    raw,
    timeout,
    description,
    schema,
    headers,
    None,
    no_annotations,
    None,
  )
}

/// The most bytes of a title kept.
const title_bytes = 256

/// The `annotations` a tool declares with the spec's types; anything else,
/// or a field of another type, is left out.
fn annotations(tool: Dynamic) -> Annotations {
  let decoder = {
    use title <- decode.then(lenient_field("title", decode.string))
    use read_only <- decode.then(lenient_field("readOnlyHint", decode.bool))
    use destructive <- decode.then(lenient_field("destructiveHint", decode.bool))
    use idempotent <- decode.then(lenient_field("idempotentHint", decode.bool))
    use open_world <- decode.then(lenient_field("openWorldHint", decode.bool))
    decode.success(Annotations(
      title: option.map(title, scalars.take_bytes(_, title_bytes)),
      read_only:,
      destructive:,
      idempotent:,
      open_world:,
    ))
  }
  decode.run(tool, decode.at(["annotations"], decoder))
  |> result.unwrap(no_annotations)
}

fn lenient_field(
  key: String,
  decoder: decode.Decoder(a),
) -> decode.Decoder(Option(a)) {
  decode.optional_field(
    key,
    None,
    decode.one_of(decode.map(decoder, Some), [decode.success(None)]),
    decode.success,
  )
}

/// A tool's `outputSchema` when it is an object within the size an input
/// schema may have. One that is not is left out, with a warning, and its
/// results are then not checked against it.
fn output_schema(
  server: String,
  tool: String,
  value: Dynamic,
) -> Option(Dynamic) {
  let declared = decode.at(["outputSchema"], decode.optional(decode.dynamic))
  case decode.run(value, declared) {
    Error(_) | Ok(None) -> None
    Ok(Some(schema)) -> {
      use <- bool.lazy_guard(when: !schema_fits(schema), return: fn() {
        unusable_output_schema(server, tool)
        None
      })
      Some(schema)
    }
  }
}

fn kind_name(kind: Kind) -> String {
  case kind {
    Tool -> "tool"
    Resource -> "resource"
    Prompt -> "prompt"
  }
}

pub fn advertised(server: String, raw: String, kind: Kind) -> String {
  let kind = kind_name(kind)
  let hash =
    digest.sha256(<<server:utf8, 0, kind:utf8, 0, raw:utf8>>)
    |> digest.hex
    |> scalars.take_bytes(10)
  let prefix =
    scalars.take_bytes("mcp_" <> fragment(server) <> "_" <> fragment(raw), 52)
  prefix <> "_" <> hash
}

fn fragment(value: String) -> String {
  let fragment =
    fragment_bytes(<<value:utf8>>, [])
    |> trim_underscores
    |> list.reverse
    |> trim_underscores
    |> string.concat
  case fragment {
    "" -> "x"
    _ -> fragment
  }
}

fn trim_underscores(parts: List(String)) -> List(String) {
  case parts {
    ["_", ..rest] -> trim_underscores(rest)
    _ -> parts
  }
}

fn fragment_bytes(bytes: BitArray, output: List(String)) -> List(String) {
  case bytes {
    <<byte, rest:bytes>> -> {
      let byte = case byte >= 65 && byte <= 90 {
        True -> byte + 32
        False -> byte
      }
      let character = case
        byte >= 97 && byte <= 122 || byte >= 48 && byte <= 57
      {
        True -> bit_array.to_string(<<byte>>) |> result.unwrap("_")
        False -> "_"
      }
      fragment_bytes(rest, [character, ..output])
    }
    _ -> output
  }
}

fn safe_schema(schema: Dynamic) -> Dynamic {
  use <- bool.guard(when: schema_fits(schema), return: schema)
  object([#("type", dynamic.string("object"))])
}

/// Whether `schema` is an object of at most 256 KiB of JSON.
fn schema_fits(schema: Dynamic) -> Bool {
  is_object(schema) && encoded_size(schema) <= 262_144
}

fn resource_operation(server: String, timeout: Int) -> Operation {
  operation(
    server,
    Resource,
    "read_resource",
    timeout,
    "Read one MCP resource from server '" <> server <> "' by exact URI.",
    arguments_schema(["uri"], [#("uri", "string")]),
    [],
  )
}

fn prompt_operation(server: String, timeout: Int) -> Operation {
  operation(
    server,
    Prompt,
    "get_prompt",
    timeout,
    "Render one MCP prompt from server '" <> server <> "' by exact name.",
    arguments_schema(["name"], [#("name", "string"), #("arguments", "object")]),
    [],
  )
}

fn arguments_schema(
  required: List(String),
  properties: List(#(String, String)),
) -> Dynamic {
  object([
    #("type", dynamic.string("object")),
    #("additionalProperties", dynamic.bool(False)),
    #("required", dynamic.list(list.map(required, dynamic.string))),
    #(
      "properties",
      object(
        list.map(properties, fn(property) {
          #(property.0, object([#("type", dynamic.string(property.1))]))
        }),
      ),
    ),
  ])
}

fn describe(description: String) -> String {
  let flat = flatten_whitespace(description) |> string.trim
  // nolint: albedo_text_scalars -- Preserve the existing catalogue grapheme limit.
  case string.length(flat) > 240 {
    // nolint: albedo_text_scalars -- Preserve the existing catalogue grapheme limit.
    True -> string.slice(flat, 0, 239) <> "…"
    False -> flat
  }
}

/// The most operations one server offers a session.
pub const server_bound = 10_000

/// The most operations every server of one bundle offers together.
pub const total_bound = 20_000

/// A server's context line names its operations only up to this many, and
/// gives their count past it.
pub const listed_bound = 64

/// The most resources, templates or prompts a context line names.
pub const summary_bound = 32

/// Each server's operations within `server_bound` and, in server order,
/// `total_bound`: its resource and prompt operations as far as they fit, then
/// its first tools, and a warning for each server that lost some.
pub fn bounded(
  catalogues: List(#(String, List(Operation), Summary)),
) -> #(List(#(String, List(Operation), Summary)), List(String)) {
  let #(kept, warnings, _) =
    list.fold(catalogues, #([], [], total_bound), fn(state, catalogue) {
      let #(kept, warnings, left) = state
      let #(name, operations, summary) = catalogue
      let count = list.length(operations)
      let allowed = int.min(int.min(count, server_bound), left)
      let warnings = case allowed < count {
        True -> [omitted(name, count, allowed), ..warnings]
        False -> warnings
      }
      let #(tools, others) =
        list.partition(operations, fn(operation) { operation.kind == Tool })
      let others = list.take(others, allowed)
      let operations =
        list.append(list.take(tools, allowed - list.length(others)), others)
      #([#(name, operations, summary), ..kept], warnings, left - allowed)
    })
  #(list.reverse(kept), list.reverse(warnings))
}

/// How many operations each server of `kept`, a bounded catalogue, may
/// serve: what `server_bound` and `total_bound` leave it after the servers
/// before it. A refresh that adds operations can then call them before the
/// session prepares again.
pub fn allowances(
  kept: List(#(String, List(Operation), Summary)),
) -> List(#(String, Int)) {
  let #(_, allowed) =
    list.map_fold(kept, total_bound, fn(left, catalogue) {
      let #(name, operations, _) = catalogue
      #(left - list.length(operations), #(name, int.min(server_bound, left)))
    })
  allowed
}

/// Discovery stops one past `server_bound`, so a count past it says only
/// that there were more.
fn omitted(server: String, count: Int, kept: Int) -> String {
  let offered = case count > server_bound {
    True -> "more than " <> int.to_string(server_bound)
    False -> int.to_string(count)
  }
  "MCP server '"
  <> server
  <> "' offers "
  <> offered
  <> " operations; the session keeps the first "
  <> int.to_string(kept)
  <> " and leaves the rest out"
}

pub fn catalogue_context(
  label: String,
  catalogues: List(#(String, List(Operation), Summary)),
) -> List(String) {
  case catalogues {
    [] -> []
    _ -> [label <> ", one JSON line each:", ..list.map(catalogues, server_line)]
  }
}

/// The first `summary_bound` items.
fn summary_json(items: List(SummaryItem), key: String) -> Dynamic {
  dynamic.list(
    list.map(list.take(items, summary_bound), fn(item) {
      object([
        #(key, dynamic.string(item.identifier)),
        #("description", dynamic.string(item.description)),
      ])
    }),
  )
}

/// How many items past `summary_bound` a server line leaves out, and the
/// call that lists them, when a binding does.
fn more_json(count: Int, listing: Option(String)) -> Dynamic {
  let more = int.to_string(count - summary_bound) <> " more"
  dynamic.string(case listing {
    Some(call) -> more <> "; " <> call <> " lists them all"
    None -> more <> ", not listed here"
  })
}

/// A server line's fields for one kind of item: none for no items, the
/// first `summary_bound`, and past that a `more` field naming the rest.
fn summary_fields(
  keys: #(String, String),
  identifier: String,
  items: List(SummaryItem),
  listing: Option(String),
) -> List(#(String, Dynamic)) {
  let #(key, more) = keys
  case items, list.length(items) {
    [], _ -> []
    _, count if count > summary_bound -> [
      #(key, summary_json(items, identifier)),
      #(more, more_json(count, listing)),
    ]
    _, _ -> [#(key, summary_json(items, identifier))]
  }
}

/// A server line's skills: none for no skills, the first `summary_bound`
/// with their URI, name and description, and past that a `moreSkills` field
/// naming the call that lists them all.
fn skill_fields(
  served: List(skills.Listed),
  listing: String,
) -> List(#(String, Dynamic)) {
  let shown =
    dynamic.list(
      list.map(list.take(served, summary_bound), fn(skill) {
        object([
          #("uri", dynamic.string(skill.uri)),
          #("name", dynamic.string(skill.name)),
          #("description", dynamic.string(describe(skill.description))),
        ])
      }),
    )
  case served, list.length(served) {
    [], _ -> []
    _, count if count > summary_bound -> [
      #("skills", shown),
      #("moreSkills", more_json(count, Some(listing))),
    ]
    _, _ -> [#("skills", shown)]
  }
}

/// A server's names, or past `listed_bound` their count and how to search
/// them.
fn operations_fields(
  name: String,
  operations: List(Operation),
) -> List(#(String, Dynamic)) {
  case list.length(operations) {
    count if count > listed_bound -> [
      #("operations", dynamic.int(count)),
      #(
        "search",
        dynamic.string(
          "mcp.search(query, server="
          <> encode_json(dynamic.string(name))
          <> ")",
        ),
      ),
    ]
    _ -> [
      #(
        "operations",
        dynamic.list(
          list.map(operations, fn(operation) { dynamic.string(operation.raw) }),
        ),
      ),
    ]
  }
}

fn server_line(catalogue: #(String, List(Operation), Summary)) -> String {
  let #(name, operations, summary) = catalogue
  let fields = [
    #("server", dynamic.string(name)),
    ..operations_fields(name, operations)
  ]
  let fields = case summary.description {
    "" -> fields
    _ ->
      list.append(fields, [
        #("description", dynamic.string(summary.description)),
      ])
  }
  let server = encode_json(dynamic.string(name))
  let fields =
    list.fold(
      [
        #(
          #("resources", "moreResources"),
          "uri",
          summary.resources,
          Some("mcp.resources.list(server=" <> server <> ")"),
        ),
        #(
          #("resourceTemplates", "moreResourceTemplates"),
          "uriTemplate",
          summary.resource_templates,
          Some("mcp.resources.templates(server=" <> server <> ")"),
        ),
        #(#("prompts", "morePrompts"), "name", summary.prompts, None),
      ],
      fields,
      fn(fields, entry) {
        let #(keys, identifier, items, listing) = entry
        list.append(fields, summary_fields(keys, identifier, items, listing))
      },
    )
  let fields =
    list.append(
      fields,
      skill_fields(summary.skills, "mcp.skills.list(server=" <> server <> ")"),
    )
  encode_json(object(fields))
}

/// One operation as `mcp.list` and `mcp.describe` answer it. With
/// `schemas`, its `parameters` schema; without, only its `arguments` names,
/// required ones first.
pub fn definition(operation: Operation, schemas: Bool) -> json.Json {
  let shape = case schemas {
    True -> [
      #("parameters", types.encode_value(operation.schema)),
      #(
        "outputSchema",
        json.nullable(operation.output_schema, types.encode_value),
      ),
    ]
    False -> [
      #("arguments", json.array(argument_names(operation), json.string)),
    ]
  }
  json.object([
    #("name", json.string(operation.advertised)),
    #("server", json.string(operation.server)),
    #("kind", json.string(kind_name(operation.kind))),
    #("tool", json.string(operation.raw)),
    #("description", json.string(operation.description)),
    #("title", json.nullable(display_title(operation), json.string)),
    #("annotations", annotations_json(operation.annotations)),
    ..shape
  ])
}

/// The title to show for an operation: the tool's own, else its
/// annotations' (schema `Tool`: "Display name precedence order is: title,
/// annotations.title, then name").
fn display_title(operation: Operation) -> Option(String) {
  option.or(operation.title, operation.annotations.title)
}

/// The annotations a server declared, under the spec's names.
fn annotations_json(annotations: Annotations) -> json.Json {
  annotation_fields(annotations, json.string, json.bool) |> json.object
}

/// Each declared annotation under its spec name, encoded by `string` and
/// `bool`.
fn annotation_fields(
  annotations: Annotations,
  string: fn(String) -> value,
  bool: fn(Bool) -> value,
) -> List(#(String, value)) {
  let hints = [
    #("readOnlyHint", annotations.read_only),
    #("destructiveHint", annotations.destructive),
    #("idempotentHint", annotations.idempotent),
    #("openWorldHint", annotations.open_world),
  ]
  let declared =
    list.filter_map(hints, fn(hint) {
      option.map(hint.1, fn(value) { #(hint.0, bool(value)) })
      |> option.to_result(Nil)
    })
  case annotations.title {
    Some(title) -> [#("title", string(title)), ..declared]
    None -> declared
  }
}

/// The most bytes of one `mcp.list` reply, wrapper and cursor included. The
/// kernel refuses a frame over 8 MiB (`albedo_link.MAX_FRAME`), and a reply
/// it refuses comes back on every reattach.
pub const page_bytes = 2_097_152

/// The operations from `offset` as `mcp.list` answers them, as many as fit
/// in `budget` bytes of JSON and at least one when `first`; the bytes they
/// took; and the offset to continue from when any are left.
pub fn page(
  operations: List(Operation),
  offset: Int,
  schemas: Bool,
  budget: Int,
  first: Bool,
) -> #(List(json.Json), Int, Option(Int)) {
  fill(list.drop(operations, offset), offset, schemas, budget, first, [], 0)
}

fn fill(
  operations: List(Operation),
  offset: Int,
  schemas: Bool,
  budget: Int,
  first: Bool,
  taken: List(json.Json),
  used: Int,
) -> #(List(json.Json), Int, Option(Int)) {
  case operations {
    [] -> #(list.reverse(taken), used, None)
    [operation, ..rest] -> {
      let entry = definition(operation, schemas)
      // The entry and the comma before it.
      let size = string.code_unit_size(json.to_string(entry)) + 1
      case fits(used + size, budget, first && taken == []) {
        True ->
          fill(rest, offset + 1, schemas, budget, first, [entry, ..taken], {
            used + size
          })
        False -> #(list.reverse(taken), used, Some(offset))
      }
    }
  }
}

/// Whether a page that would hold `bytes` may take the next entry: within
/// `budget`, or the one entry a page must hold to make progress.
fn fits(bytes: Int, budget: Int, needed: Bool) -> Bool {
  needed || bytes <= budget
}

fn argument_names(operation: Operation) -> List(String) {
  let required =
    decode.run(
      operation.schema,
      decode.at(["required"], decode.list(decode.string)),
    )
    |> result.unwrap([])
  let properties =
    decode.run(
      operation.schema,
      decode.at(["properties"], decode.dict(decode.string, decode.dynamic)),
    )
    |> result.map(dict.keys)
    |> result.unwrap([])
  list.append(
    required,
    list.filter(properties, fn(name) { !list.contains(required, name) }),
  )
}

/// The one operation `name` means: its advertised name, or `server/tool`.
/// Error when none or more than one does.
pub fn named(
  operations: List(Operation),
  name: String,
) -> Result(Operation, Nil) {
  let matches = case string.split_once(name, "/") {
    Ok(#(server, tool)) ->
      list.filter(operations, fn(operation) {
        operation.server == server && operation.raw == tool
      })
    Error(Nil) ->
      list.filter(operations, fn(operation) { operation.advertised == name })
  }
  case matches {
    [operation] -> Ok(operation)
    _ -> Error(Nil)
  }
}

/// One `mcp.search` result: no schema, and the server's own description cut
/// to `summary_chars`.
pub type Found {
  Found(
    score: Int,
    name: String,
    server: String,
    kind: Kind,
    tool: String,
    description: String,
    title: Option(String),
    annotations: Annotations,
  )
}

/// A result's description, in Unicode scalars.
const summary_chars = 300

/// The most query words a search compares, the first ones.
const query_words = 32

/// The most bytes of a query a search reads, so a huge query is cut before
/// it is split into words: splitting 32 MiB took 9 s, past the 5 s lookup
/// deadline.
const query_bytes = 4096

/// The operations sharing words with `query`, best first, at most `limit`.
/// A query word found in the server and tool names or the title counts 2 and
/// one found in the server's own description counts 1; a word matches one it
/// equals or, from three letters, begins, ignoring the case of ASCII letters.
/// Only the first `query_words` words within the first `query_bytes` of
/// `query` count.
pub fn search(
  operations: List(Operation),
  query: String,
  limit: Int,
) -> List(Found) {
  let terms =
    words(scalars.take_bytes(query, query_bytes))
    |> list.take(query_words)
    |> list.filter_map(word_pattern)
  operations
  |> list.filter_map(fn(operation) {
    let own = own_description(operation)
    case score(terms, operation, own) {
      0 -> Error(Nil)
      points ->
        Ok(Found(
          points,
          operation.advertised,
          operation.server,
          operation.kind,
          operation.raw,
          scalars.take(own, summary_chars),
          display_title(operation),
          operation.annotations,
        ))
    }
  })
  |> rank(limit)
}

/// `found` best first, ties by `server/tool`, at most `limit`.
pub fn rank(found: List(Found), limit: Int) -> List(Found) {
  found
  |> list.sort(better)
  |> list.take(int.max(limit, 0))
}

fn better(left: Found, right: Found) -> Order {
  case int.compare(right.score, left.score) {
    order.Eq ->
      string.compare(
        left.server <> "/" <> left.tool,
        right.server <> "/" <> right.tool,
      )
    other -> other
  }
}

pub fn found_json(found: Found) -> json.Json {
  json.object([
    #("name", json.string(found.name)),
    #("server", json.string(found.server)),
    #("kind", json.string(kind_name(found.kind))),
    #("tool", json.string(found.tool)),
    #("description", json.string(found.description)),
    #("title", json.nullable(found.title, json.string)),
    #("annotations", annotations_json(found.annotations)),
    #("score", json.int(found.score)),
  ])
}

fn score(terms: List(Regexp), operation: Operation, own: String) -> Int {
  let titled = option.values([display_title(operation)])
  let name = string.join([operation.server, operation.raw, ..titled], " ")
  list.fold(terms, 0, fn(total, term) {
    total + 2 * matched(term, name) + matched(term, own)
  })
}

/// A query word as the text it matches: at the start of a word, and for a
/// word under three letters also at its end. Matching the text, rather
/// than splitting every description into words on every search, keeps a
/// search of 10,000 long descriptions within the lookup deadline.
fn word_pattern(term: String) -> Result(Regexp, Nil) {
  let end = case string.code_unit_size(term) < 3 {
    True -> "(?![a-z0-9])"
    False -> ""
  }
  regexp.compile(
    "(?<![a-z0-9])" <> term <> end,
    regexp.Options(case_insensitive: True, multi_line: False),
  )
  |> result.replace_error(Nil)
}

fn matched(term: Regexp, text: String) -> Int {
  use <- bool.guard(when: regexp.check(term, text), return: 1)
  0
}

/// The distinct runs of ASCII letters and digits in `text`, lowercased, in
/// the order they first appear.
@internal
pub fn words(text: String) -> List(String) {
  word_runs(<<string.lowercase(text):utf8>>, <<>>, [])
  |> list.reverse
  |> list.unique
}

fn word_runs(
  bytes: BitArray,
  run: BitArray,
  found: List(String),
) -> List(String) {
  case bytes {
    <<byte, rest:bytes>> ->
      case word_byte(byte) {
        True -> word_runs(rest, <<run:bits, byte>>, found)
        False -> word_runs(rest, <<>>, with_run(found, run))
      }
    _ -> with_run(found, run)
  }
}

/// A lowercase ASCII letter or digit.
fn word_byte(byte: Int) -> Bool {
  let letter = byte >= 97 && byte <= 122
  letter || { byte >= 48 && byte <= 57 }
}

fn with_run(found: List(String), run: BitArray) -> List(String) {
  case bit_array.to_string(run) {
    Ok("") | Error(Nil) -> found
    Ok(word) -> [word, ..found]
  }
}

/// The server's description, without the untrusted-tool label discovery puts
/// in front of it for the model.
@internal
pub fn own_description(operation: Operation) -> String {
  let label =
    "Untrusted remote MCP tool '"
    <> operation.raw
    <> "' from server '"
    <> operation.server
    <> "'. "
  let size = string.code_unit_size(label)
  let prefix = <<label:utf8>>
  case <<operation.description:utf8>> {
    <<head:bytes-size(size), rest:bytes>> if head == prefix ->
      bit_array.to_string(rest) |> result.unwrap(operation.description)
    _ -> operation.description
  }
}

fn encoded_size(value: Dynamic) -> Int {
  encode_json(value) |> string.code_unit_size
}

fn encode_json(value: Dynamic) -> String {
  types.encode_value(value) |> json.to_string
}

/// Each run of ASCII whitespace as one space.
fn flatten_whitespace(value: String) -> String {
  case string.utf_codepoint(32) {
    Error(Nil) -> value
    Ok(space) ->
      value
      |> string.to_utf_codepoints
      |> list.fold(#([], False), fn(state, codepoint) {
        let #(output, spaced) = state
        case string.utf_codepoint_to_int(codepoint) {
          9 | 10 | 11 | 12 | 13 | 32 if spaced -> state
          9 | 10 | 11 | 12 | 13 | 32 -> #([space, ..output], True)
          _ -> #([codepoint, ..output], False)
        }
      })
      |> fn(state) { list.reverse(state.0) }
      |> string.from_utf_codepoints
  }
}

fn repeated_tools(server: String, repeats: Int) -> Nil {
  log.warning(
    "MCP server "
    <> server
    <> " lists "
    <> int.to_string(repeats)
    <> " tools under a name it already used; only the first of each is kept",
  )
}

/// The most bytes of a tool's name. A longer one is left out, so one
/// operation's listing entry stays far under `page_bytes`.
const tool_name_bytes = 1024

fn long_tool_name(server: String) -> Nil {
  log.warning(
    "MCP server "
    <> server
    <> ": a tool's name is over 1 KiB, and the tool is left out",
  )
}

fn unusable_output_schema(server: String, tool: String) -> Nil {
  log.warning(
    "MCP server "
    <> server
    <> ": tool "
    <> tool
    <> " has an outputSchema that is not an object of at most 256 KiB; its results are not checked against it",
  )
}

fn invalid_annotation(server: String, tool: String) -> Nil {
  log.warning(
    "MCP server "
    <> server
    <> ": tool "
    <> tool
    <> " has an invalid x-mcp-header and is left out",
  )
}

// Saved catalogues use the version 2 external-term cache: atom-keyed maps,
// not Gleam records, so old and new daemons read the same rows.

/// A catalogue as saved in `mcp_catalogues`.
pub fn encode(catalogue: #(List(Operation), Summary)) -> BitArray {
  let #(operations, summary) = catalogue
  term_codec.encode(#(
    2,
    list.map(operations, saved_operation),
    saved_summary(summary),
  ))
}

/// The catalogue a saved row holds, or None when it is not one this daemon
/// can read.
pub fn saved(value: Option(BitArray)) -> Option(#(List(Operation), Summary)) {
  case value {
    None -> None
    Some(encoded) -> {
      // Safe decoding refuses atoms this node has not created. Create the
      // cache's atoms here rather than rely on the compiler keeping them as
      // this module's literals. Any other atom still rejects the row.
      let _created = cache_atoms()
      case term_codec.decode_safe(encoded) {
        Error(Nil) -> None
        Ok(term) -> decode.run(term, saved_decoder()) |> option.from_result
      }
    }
  }
}

/// Every atom a version 2 cache holds: the map keys, the operation kinds and
/// the JSON literals a schema holds. `saved` calls this before safe decode,
/// and tests hold the encoder to it.
pub fn cache_atoms() -> List(atom.Atom) {
  [
    atom.create("advertised"),
    atom.create("server"),
    atom.create("kind"),
    atom.create("raw"),
    atom.create("timeout"),
    atom.create("description"),
    atom.create("schema"),
    atom.create("headers"),
    atom.create("resources"),
    atom.create("resource_templates"),
    atom.create("prompts"),
    atom.create("skills"),
    atom.create("tool"),
    atom.create("resource"),
    atom.create("prompt"),
    atom.create("title"),
    atom.create("annotations"),
    atom.create("output_schema"),
    atom.create("true"),
    atom.create("false"),
    atom.create("null"),
  ]
}

fn saved_operation(operation: Operation) -> Dynamic {
  let fields = [
    #(
      atom.to_dynamic(atom.create("advertised")),
      dynamic.string(operation.advertised),
    ),
    #(atom.to_dynamic(atom.create("server")), dynamic.string(operation.server)),
    #(atom.to_dynamic(atom.create("kind")), term.to_dynamic(operation.kind)),
    #(atom.to_dynamic(atom.create("raw")), dynamic.string(operation.raw)),
    #(atom.to_dynamic(atom.create("timeout")), dynamic.int(operation.timeout)),
    #(
      atom.to_dynamic(atom.create("description")),
      dynamic.string(operation.description),
    ),
    #(atom.to_dynamic(atom.create("schema")), operation.schema),
    ..saved_metadata(operation)
  ]
  case operation.headers {
    [] -> dynamic.properties(fields)
    headers ->
      dynamic.properties([
        #(
          atom.to_dynamic(atom.create("headers")),
          dynamic.list(
            list.map(headers, fn(header) {
              dynamic.array([
                dynamic.list(list.map(header.0, dynamic.string)),
                dynamic.string(header.1),
              ])
            }),
          ),
        ),
        ..fields
      ])
  }
}

/// A tool's title, annotations and output schema, each saved only when the
/// server gave it, so an operation without them saves as before.
fn saved_metadata(operation: Operation) -> List(#(Dynamic, Dynamic)) {
  let title = case operation.title {
    Some(title) -> [
      #(atom.to_dynamic(atom.create("title")), dynamic.string(title)),
    ]
    None -> []
  }
  let annotations = case
    annotation_fields(operation.annotations, dynamic.string, dynamic.bool)
  {
    [] -> []
    fields -> [#(atom.to_dynamic(atom.create("annotations")), object(fields))]
  }
  let output = case operation.output_schema {
    Some(schema) -> [#(atom.to_dynamic(atom.create("output_schema")), schema)]
    None -> []
  }
  list.flatten([title, annotations, output])
}

/// The `skills` key is written only for a server that serves skills, so a
/// summary without them saves as it did before they existed, and a daemon
/// from before then still reads it.
fn saved_summary(summary: Summary) -> Dynamic {
  let served = case summary.skills {
    [] -> []
    found -> [
      #(
        atom.to_dynamic(atom.create("skills")),
        dynamic.list(
          list.map(found, fn(skill) {
            object([
              #("uri", dynamic.string(skill.uri)),
              #("name", dynamic.string(skill.name)),
              #("description", dynamic.string(skill.description)),
            ])
          }),
        ),
      ),
    ]
  }
  dynamic.properties([
    #(
      atom.to_dynamic(atom.create("description")),
      dynamic.string(summary.description),
    ),
    #(
      atom.to_dynamic(atom.create("resources")),
      saved_items(summary.resources, "uri"),
    ),
    #(
      atom.to_dynamic(atom.create("resource_templates")),
      saved_items(summary.resource_templates, "uriTemplate"),
    ),
    #(
      atom.to_dynamic(atom.create("prompts")),
      saved_items(summary.prompts, "name"),
    ),
    ..served
  ])
}

fn saved_items(items: List(SummaryItem), name: String) -> Dynamic {
  dynamic.list(
    list.map(items, fn(item) {
      object([
        #(name, dynamic.string(item.identifier)),
        #("description", dynamic.string(item.description)),
      ])
    }),
  )
}

fn saved_decoder() -> decode.Decoder(#(List(Operation), Summary)) {
  use <- tuple(3)
  use version <- decode.field(0, decode.int)
  use operations <- decode.field(1, decode.list(saved_operation_decoder()))
  use summary <- decode.field(2, saved_summary_decoder())
  case version {
    2 -> decode.success(#(operations, summary))
    _ -> decode.failure(#(operations, summary), "version 2 catalogue")
  }
}

/// `next` for an Erlang tuple of exactly `size` elements.
fn tuple(size: Int, next: fn() -> decode.Decoder(a)) -> decode.Decoder(a) {
  use value <- decode.then(decode.dynamic)
  let sized =
    dynamic.classify(value) == "Array"
    && result.is_ok(decode.run(value, decode.at([size - 1], decode.dynamic)))
    && result.is_error(decode.run(value, decode.at([size], decode.dynamic)))
  case sized {
    True -> next()
    False -> decode.then(decode.failure(Nil, "tuple"), fn(_) { next() })
  }
}

fn saved_operation_decoder() -> decode.Decoder(Operation) {
  use advertised <- decode.field(
    atom.to_dynamic(atom.create("advertised")),
    decode.string,
  )
  use server <- decode.field(
    atom.to_dynamic(atom.create("server")),
    decode.string,
  )
  use kind <- decode.field(atom.to_dynamic(atom.create("kind")), kind_decoder())
  use raw <- decode.field(atom.to_dynamic(atom.create("raw")), decode.string)
  use timeout <- decode.field(
    atom.to_dynamic(atom.create("timeout")),
    decode.int,
  )
  use description <- decode.field(
    atom.to_dynamic(atom.create("description")),
    decode.string,
  )
  use schema <- decode.field(
    atom.to_dynamic(atom.create("schema")),
    decode.dynamic,
  )
  use headers <- decode.optional_field(
    atom.to_dynamic(atom.create("headers")),
    [],
    decode.list({
      use <- tuple(2)
      use path <- decode.field(0, decode.list(decode.string))
      use name <- decode.field(1, decode.string)
      decode.success(#(path, name))
    }),
  )
  use title <- decode.optional_field(
    atom.to_dynamic(atom.create("title")),
    None,
    decode.map(decode.string, Some),
  )
  use annotations <- decode.optional_field(
    atom.to_dynamic(atom.create("annotations")),
    no_annotations,
    saved_annotations_decoder(),
  )
  use output_schema <- decode.optional_field(
    atom.to_dynamic(atom.create("output_schema")),
    None,
    decode.map(decode.dynamic, Some),
  )
  let operation =
    Operation(
      advertised,
      server,
      kind,
      raw,
      timeout,
      description,
      schema,
      headers,
      title,
      annotations,
      output_schema,
    )
  case saved_schemas(operation) {
    True -> decode.success(operation)
    False -> decode.failure(operation, "object schema")
  }
}

/// Whether a saved operation's schemas are objects, as discovery keeps them.
fn saved_schemas(operation: Operation) -> Bool {
  let output = option.map(operation.output_schema, is_object)
  is_object(operation.schema) && option.unwrap(output, True)
}

fn saved_annotations_decoder() -> decode.Decoder(Annotations) {
  let hint = fn(name, next) {
    decode.optional_field(name, None, decode.map(decode.bool, Some), next)
  }
  use title <- decode.optional_field(
    "title",
    None,
    decode.map(decode.string, Some),
  )
  use read_only <- hint("readOnlyHint")
  use destructive <- hint("destructiveHint")
  use idempotent <- hint("idempotentHint")
  use open_world <- hint("openWorldHint")
  decode.success(Annotations(
    title:,
    read_only:,
    destructive:,
    idempotent:,
    open_world:,
  ))
}

fn kind_decoder() -> decode.Decoder(Kind) {
  use kind <- decode.then(atom.decoder())
  case atom.to_string(kind) {
    "tool" -> decode.success(Tool)
    "resource" -> decode.success(Resource)
    "prompt" -> decode.success(Prompt)
    _ -> decode.failure(Tool, "operation kind")
  }
}

fn saved_summary_decoder() -> decode.Decoder(Summary) {
  use _ <- decode.then(decode.dict(decode.dynamic, decode.dynamic))
  use description <- decode.optional_field(
    atom.to_dynamic(atom.create("description")),
    "",
    decode.string,
  )
  use resources <- decode.optional_field(
    atom.to_dynamic(atom.create("resources")),
    [],
    decode.list(saved_item_decoder("uri")),
  )
  use templates <- decode.optional_field(
    atom.to_dynamic(atom.create("resource_templates")),
    [],
    decode.list(saved_item_decoder("uriTemplate")),
  )
  use prompts <- decode.optional_field(
    atom.to_dynamic(atom.create("prompts")),
    [],
    decode.list(saved_item_decoder("name")),
  )
  // A cache saved before skills holds none; the first check after an upgrade
  // finds the catalogue changed and saves them.
  use served_skills <- decode.optional_field(
    atom.to_dynamic(atom.create("skills")),
    [],
    decode.list({
      use uri <- decode.field("uri", decode.string)
      use name <- decode.field("name", decode.string)
      use description <- decode.field("description", decode.string)
      decode.success(skills.Listed(uri, name, description))
    }),
  )
  decode.success(Summary(
    description,
    resources,
    templates,
    prompts,
    served_skills,
  ))
}

fn saved_item_decoder(name: String) -> decode.Decoder(SummaryItem) {
  use _ <- decode.then(decode.dict(decode.dynamic, decode.dynamic))
  use identifier <- decode.optional_field(name, "", decode.string)
  use description <- decode.optional_field("description", "", decode.string)
  decode.success(SummaryItem(identifier, description))
}
