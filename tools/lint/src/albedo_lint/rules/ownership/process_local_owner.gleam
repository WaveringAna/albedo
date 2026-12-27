//// `albedo_process/local` and `albedo_process/flag` own Erlang process
//// dictionary access (`erlang:get`, `erlang:put`, `erlang:erase`) across
//// albedo and its workspace packages (robot-docs/gleam-lint.md, "Process-local
//// ownership rule"). Lower-tier workspace packages that do not depend on
//// `albedo_process` are listed in `edges` per function with a reason and
//// verified by `albedo-lint --check-allowlists`.

import albedo_lint/edge_scan
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/list
import gleam/result
import glinter/rule
import simplifile

const name = "albedo_process_local_owner"

const owners = ["albedo_process/local", "albedo_process/flag"]

const dict_functions = ["get", "put", "erase"]

/// Source modules outside `albedo_process/local` and `albedo_process/flag`
/// allowed to declare specific `erlang:{get,put,erase}` externals, by module
/// path. Each entry lists the exact functions permitted and why.
pub const edges = [
  #(
    "albedo_http",
    ["get", "put", "erase"],
    "albedo_http sits below albedo_process and stores per-connection streaming state in the caller's process dictionary",
  ),
  #(
    "albedo_property",
    ["get", "put"],
    "albedo_property does not depend on albedo_process and tracks shrink deadlines across qcheck callbacks",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge function no longer matches any `@external(erlang, "erlang", ...)`
  /// declaration in the named module.
  StaleEdge(module: String, function: String)
  /// Reading the module's source file failed for a reason other than absence.
  UnreadableFile(path: String, reason: simplifile.FileError)
  /// The module named by `edges` could not be parsed by Glance.
  ParseError(path: String)
}

/// Checks every `#(module, functions, reason)` entry in `edge_list` against
/// the indexed first-party sources, reporting unreadable files, parse errors,
/// and stale edges distinctly.
pub fn stale_edges(
  indexed: Index,
  edge_list: List(#(String, List(String), String)),
) -> List(EdgeProblem) {
  let needed_modules = list.map(edge_list, fn(edge) { edge.0 }) |> list.unique
  let inspected =
    index.sources(indexed)
    |> list.filter_map(inspect_source(_, needed_modules))
  let scan = edge_scan.collect(inspected, [], list.append)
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
    list.flat_map(edge_list, fn(edge) {
      let #(module_name, functions, _) = edge
      case list.contains(read_failures.modules, module_name) {
        True -> []
        False -> {
          let found = dict.get(scan.found, module_name) |> result.unwrap([])
          missing_functions(module_name, functions, found)
        }
      }
    })
  list.flatten([read_failures.errors, parse_errors, stale])
}

fn probe_unreadable_module(
  indexed: Index,
  module_name: String,
) -> Result(EdgeProblem, Nil) {
  let root = index.root(indexed)
  let candidates = [
    "src/" <> module_name <> ".gleam",
    ..list.map(index.workspace_packages(root), fn(package) {
      package <> "/src/" <> module_name <> ".gleam"
    })
  ]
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
) -> Result(#(String, Result(List(String), String)), Nil) {
  let #(path, source) = file
  use module_name <- result.try(layout.module_of(path))
  case list.contains(needed_modules, module_name) {
    False -> Error(Nil)
    True ->
      case glance.module(source) {
        Ok(parsed) ->
          Ok(#(
            module_name,
            Ok(
              dict_externals(parsed)
              |> list.map(fn(found) { found.0 })
              |> list.unique,
            ),
          ))
        Error(_) -> Ok(#(module_name, Error(path)))
      }
  }
}

fn missing_functions(
  module_name: String,
  functions: List(String),
  found: List(String),
) -> List(EdgeProblem) {
  list.filter_map(functions, fn(function) {
    case list.contains(found, function) {
      True -> Error(Nil)
      False -> Ok(StaleEdge(module_name, function))
    }
  })
}

pub fn describe_stale(problem: EdgeProblem) -> String {
  case problem {
    StaleEdge(module:, function:) ->
      module
      <> ": "
      <> name
      <> ": the edge entry for erlang:"
      <> function
      <> " matches no @external declaration. Delete it from tools/lint/src/albedo_lint/rules/ownership/process_local_owner.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking process_local_owner edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking process_local_owner edges."
  }
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let modules =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.filter(fn(path) { !list.contains(owners, path) })
      case modules {
        [] -> []
        _ -> check_module(module, modules)
      }
    },
  )
}

fn check_module(
  module: glance.Module,
  modules: List(String),
) -> List(rule.RuleError) {
  dict_externals(module)
  |> list.filter_map(fn(found) {
    let #(function, location) = found
    case list.any(modules, fn(path) { !allowed_edge(path, function) }) {
      True -> Ok(dict_error(function, location))
      False -> Error(Nil)
    }
  })
}

fn allowed_edge(path: String, function: String) -> Bool {
  list.any(edges, fn(edge) {
    layout.within(path, edge.0) && list.contains(edge.1, function)
  })
}

fn dict_externals(module: glance.Module) -> List(#(String, glance.Span)) {
  list.flat_map(module.functions, function_dict_externals)
}

fn function_dict_externals(
  definition: glance.Definition(glance.Function),
) -> List(#(String, glance.Span)) {
  let location = definition.definition.location
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, "erlang"),
          glance.String(_, function),
        ],
      ) ->
        case list.contains(dict_functions, function) {
          True -> Ok(#(function, location))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn dict_error(function: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "erlang:"
      <> function
      <> " accesses the process dictionary outside albedo_process/local or albedo_process/flag",
    details: "Use albedo_process/local (key, get, put, take, with_value, peek) or albedo_process/flag (set, is_set, clear) instead of declaring direct erlang:get/put/erase externals.",
    location:,
  )
}
