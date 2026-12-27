//// `albedo_process` owns process termination (`unlink_and_kill` and
//// `start_linked_worker`) across first-party source modules
//// (robot-docs/gleam-lint.md, "Process kill rule"). Raw `process.kill` calls
//// outside `albedo_process` are flagged so linked workers are unlinked before
//// killing; same-tier packages that cannot depend on `albedo_process` are
//// listed in `edges` and verified by `albedo-lint --check-allowlists`.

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

const name = "albedo_process_kill"

const target_module = "gleam/erlang/process"

const default_qualifier = "process"

const target_member = "kill"

/// Source modules at or below `albedo_process`'s package tier (tier 2) allowed
/// to call `gleam/erlang/process.kill`, by module path with reason.
pub const edges = [
  #(
    "albedo_http/connect",
    "albedo_http sits at tier 2 (same tier as albedo_process) and kills unlinked dial coordinator and attempt workers",
  ),
  #(
    "albedo_http/pool",
    "albedo_http sits at tier 2 (same tier as albedo_process) and kills unlinked pool worker after registration race",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge module no longer references `gleam/erlang/process.kill`.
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
  let direct = case string.starts_with(top, layout.extension_package) {
    True -> [
      "extensions/"
      <> string.drop_start(top, string.length(layout.extension_package))
      <> "/src/"
      <> module_name
      <> ".gleam",
    ]
    False -> [
      "apps/" <> top <> "/src/" <> module_name <> ".gleam",
      "packages/" <> top <> "/src/" <> module_name <> ".gleam",
    ]
  }
  let candidates =
    list.flatten([
      ["src/" <> module_name <> ".gleam"],
      direct,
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
        Ok(parsed) -> Ok(#(module_name, Ok(kill_references(parsed) != [])))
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
      <> ": the edge entry for gleam/erlang/process.kill matches no call, reference, or unqualified import. Delete it from tools/lint/src/albedo_lint/rules/ownership/process_kill.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking process_kill edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking process_kill edges."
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
        |> list.any(fn(path) { !is_owner(path) && !allowed_edge(path) })
      case unchecked {
        False -> []
        True ->
          kill_references(module)
          |> list.map(kill_error)
      }
    },
  )
}

fn is_owner(module: String) -> Bool {
  layout.within(module, "albedo_process")
  || layout.within(module, "albedo_process/")
}

fn allowed_edge(path: String) -> Bool {
  list.any(edges, fn(edge) { layout.within(path, edge.0) })
}

fn kill_references(module: glance.Module) -> List(glance.Span) {
  expressions.member_references(
    module,
    target_module,
    default_qualifier,
    target_member,
  )
}

fn kill_error(location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "process.kill bypasses albedo_process.unlink_and_kill",
    details: "Use albedo_process.unlink_and_kill(pid) for linked workers, or add a reasoned // nolint: albedo_process_kill -- <reason> comment for unlinked or self-kill call sites.",
    location:,
  )
}
