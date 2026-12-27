//// Forbids new hand-rolled `gleam/json.object` calls in daemon HTTP handlers
//// under `apps/albedo/src/albedo/http/` (`albedo/http/*`), steering responses
//// onto generated `albedo_wire` records and encoders
//// (docs/contributing-api.md, robot-docs/gleam-lint.md). Existing legacy
//// handler modules are frozen in `edges` and verified by
//// `albedo-lint --check-allowlists` so entries are removed as modules migrate.

import albedo_lint/edge_scan
import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/list
import gleam/result
import gleam/string
import glinter/rule
import simplifile

const name = "albedo_http_json_object"

const http_prefix = "albedo/http/"

const target_module = "gleam/json"

const default_qualifier = "json"

const target_member = "object"

/// Audited legacy daemon HTTP modules under `albedo/http/` still using
/// `json.object` pending migration to `albedo_wire` codecs, verified by
/// `albedo-lint --check-allowlists`.
pub const edges = [
  #(
    "albedo/http/connections/http_acp",
    "legacy ACP plan response wrapper pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_active_output",
    "legacy active-output response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/http_api",
    "legacy HTTP input/wire JSON helpers pending albedo_wire migration",
  ),
  #(
    "albedo/http/connections/http_auth",
    "legacy auth response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/connections/http_catalog",
    "legacy catalog response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/configuration/http_configuration",
    "legacy configuration response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/events/http_events",
    "legacy SSE event envelope encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/transport/http_forwarding",
    "legacy mail forwarding envelope encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/transfer/http_moves",
    "legacy transfer protocol/occurrences response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/configuration/http_resources",
    "legacy workspace directory response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_session_actions",
    "legacy session action response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_session_collection",
    "legacy session collection and SSE encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_session_inputs",
    "legacy session input response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_session_resource",
    "legacy session resource response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_session_stream",
    "legacy session stream SSE encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_sessions",
    "legacy session handler response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_shell_commands",
    "legacy shell command response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_side_questions",
    "legacy side question envelope encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/connections/http_terminals",
    "legacy terminal HTTP and WebSocket frame encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/sessions/http_transcript",
    "legacy transcript response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/transfer/http_transfers",
    "legacy transfer response encoding pending albedo_wire migration",
  ),
  #(
    "albedo/http/configuration/http_wire",
    "legacy shared HTTP JSON encoders pending albedo_wire migration",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge module no longer references `gleam/json.object`.
  StaleEdge(module: String)
  /// Reading the module's source file failed for a reason other than absence.
  UnreadableFile(path: String, reason: simplifile.FileError)
  /// The module named by `edges` could not be parsed by Glance.
  ParseError(path: String)
}

/// Checks every `#(module, reason)` entry in `edge_list` against the indexed
/// first-party sources, reporting unreadable files, parse errors, and stale
/// edges distinctly.
pub fn stale_edges(
  indexed: Index,
  edge_list: List(#(String, String)),
) -> List(EdgeProblem) {
  let needed_modules = list.map(edge_list, fn(edge) { edge.0 }) |> list.unique
  let inspected =
    index.sources(indexed)
    |> list.filter_map(inspect_source(_, needed_modules))
  let scan = edge_scan.collect(inspected, False, fn(a, b) { a || b })
  let parse_errors =
    list.map(scan.failures, fn(failure) { ParseError(failure.1) })
  let read_failures =
    edge_scan.read_failures(
      indexed,
      needed_modules,
      scan,
      UnreadableFile,
      probe_unreadable_module(indexed, _),
    )
  let stale =
    list.filter_map(edge_list, fn(edge) {
      let #(module_name, _) = edge
      case
        list.contains(read_failures.modules, module_name)
        || result.unwrap(dict.get(scan.found, module_name), False)
      {
        True -> Error(Nil)
        False -> Ok(StaleEdge(module_name))
      }
    })
  list.flatten([read_failures.errors, parse_errors, stale])
}

fn probe_unreadable_module(
  indexed: Index,
  module_name: String,
) -> Result(EdgeProblem, Nil) {
  let root = index.root(indexed)
  let top = case string.split(module_name, "/") {
    [first, ..] -> first
    [] -> module_name
  }
  let candidates =
    list.flatten([
      [
        "src/" <> module_name <> ".gleam",
        "apps/" <> top <> "/src/" <> module_name <> ".gleam",
      ],
      list.map(index.workspace_packages(root), fn(package) {
        package <> "/src/" <> module_name <> ".gleam"
      }),
    ])
    |> list.unique
  list.find_map(candidates, fn(path) {
    case simplifile.read(root <> path) {
      Ok(_) | Error(simplifile.Enoent) -> Error(Nil)
      Error(reason) -> Ok(UnreadableFile(path:, reason:))
    }
  })
}

fn inspect_source(
  file: #(String, String),
  needed_modules: List(String),
) -> Result(#(String, Result(Bool, String)), Nil) {
  let #(path, source) = file
  use module_name <- result.try(layout.module_of(path))
  case list.contains(needed_modules, module_name) {
    False -> Error(Nil)
    True ->
      case glance.module(source) {
        Ok(parsed) ->
          Ok(#(module_name, Ok(json_object_references(parsed) != [])))
        Error(_) -> Ok(#(module_name, Error(path)))
      }
  }
}

pub fn describe_stale(problem: EdgeProblem) -> String {
  case problem {
    StaleEdge(module:) ->
      module
      <> ": "
      <> name
      <> ": the edge entry for gleam/json.object matches no call, reference, or unqualified import. Delete it from tools/lint/src/albedo_lint/rules/quality/http_json_object.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking http_json_object edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking http_json_object edges."
  }
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) {
          layout.within(path, http_prefix) && !allowed_edge(path)
        })
      case unchecked {
        False -> []
        True ->
          json_object_references(module)
          |> list.map(json_object_error)
      }
    },
  )
}

fn allowed_edge(path: String) -> Bool {
  list.any(edges, fn(edge) { layout.within(path, edge.0) })
}

fn json_object_references(module: glance.Module) -> List(glance.Span) {
  expressions.member_references(
    module,
    target_module,
    default_qualifier,
    target_member,
  )
}

fn json_object_error(location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "hand-rolled json.object in daemon HTTP handler",
    details: "Encode daemon HTTP responses using generated albedo_wire records and encoders (see docs/contributing-api.md) instead of hand-rolling json.object.",
    location:,
  )
}
