//// Forbids reading a raw JSON body with `albedo_sdk/http_api` (`json_body`,
//// `strict_json_bytes`) in daemon HTTP handlers under
//// `apps/albedo/src/albedo/http/` (`albedo/http/*`), steering request
//// decoding onto `schema_body` and generated `albedo_wire` decoders
//// (docs/contributing-api.md, robot-docs/gleam-lint.md). Unavoidable edges
//// such as refusal-recovery transport decoding are frozen in `edges` and
//// verified by `albedo-lint --check-allowlists`.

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

const name = "albedo_http_manual_decoder"

const http_prefix = "albedo/http/"

const target_module = "albedo_sdk/http_api"

const default_qualifier = "http_api"

const target_members = ["json_body", "strict_json_bytes"]

/// Modules that need the parsed body before, or instead of, a generated
/// request schema. Remove an edge when its last such use goes away. The
/// allowlist check rejects stale entries.
pub const edges = [
  #(
    "albedo/http/http_api",
    "refusal-recovery transport decoding for input replay",
  ),
  #(
    "albedo/http/transfer/http_transfers",
    "checks a manifest's JSON syntax, then stages its original text",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge module no longer references any forbidden manual decoder helper.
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
          Ok(#(module_name, Ok(manual_decoder_references(parsed) != [])))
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
      <> ": the edge entry for albedo_sdk/http_api manual decoders matches no call, reference, or unqualified import. Delete it from tools/lint/src/albedo_lint/rules/quality/http_manual_decoder.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking http_manual_decoder edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking http_manual_decoder edges."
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
          manual_decoder_references(module)
          |> list.map(manual_decoder_error)
      }
    },
  )
}

fn allowed_edge(path: String) -> Bool {
  list.any(edges, fn(edge) { layout.within(path, edge.0) })
}

fn manual_decoder_references(module: glance.Module) -> List(glance.Span) {
  list.flat_map(target_members, fn(member) {
    expressions.member_references(
      module,
      target_module,
      default_qualifier,
      member,
    )
  })
}

fn manual_decoder_error(location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "manual request decoder in daemon HTTP handler",
    details: "Decode daemon HTTP requests using sdk_http_api.schema_body and generated albedo_wire decoders (see docs/contributing-api.md) instead of reading the raw body with http_api.json_body or strict_json_bytes.",
    location:,
  )
}
