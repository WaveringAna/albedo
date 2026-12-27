//// `albedo_env` owns OS process/platform queries (`os:getpid`, `os:type`) and
//// `os:cmd` is banned unconditionally across albedo and its workspace packages
//// (robot-docs/gleam-lint.md, "OS ownership rule"). `albedo_env_owner` covers
//// `os:{getenv,putenv,unsetenv,env}`; this rule locks down every other `os:*`
//// external. Dedicated package owners (`albedo_clock` for `os:system_time`,
//// `albedo_ports` for `os:find_executable`) and lower-tier edges (`albedo_http`
//// for `os:type`) are listed in `edges` per function with a reason and verified
//// by `albedo-lint --check-allowlists`.

import albedo_lint/edge_scan
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/list
import gleam/result
import gleam/string
import glinter/rule
import simplifile

const name = "albedo_os_owner"

const owner = "albedo_env"

/// Functions `albedo_env` owns under this rule (`os:cmd` stays banned even in
/// `albedo_env`).
const owner_functions = ["getpid", "type"]

/// Environment functions already enforced by `albedo_env_owner`.
const env_functions = ["getenv", "putenv", "unsetenv", "env"]

/// Source modules outside `albedo_env` allowed to declare specific non-env
/// `os:*` externals, by module path. Each entry lists the exact functions
/// permitted and why.
pub const edges = [
  #("albedo_clock", ["system_time"], "albedo_clock owns OS wall-clock reads"),
  #(
    "albedo_ports",
    ["find_executable"],
    "albedo_ports owns executable lookup on PATH for port launches",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge function no longer matches any `@external(erlang, "os", ...)`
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
  let discovery_errors =
    index.discovery_errors(indexed)
    |> list.map(fn(entry) { UnreadableFile(path: entry.0, reason: entry.1) })
  let has_discovery_errors = discovery_errors != []
  let probe = case has_discovery_errors {
    True -> fn(_) { Error(Nil) }
    False -> probe_unreadable_module(indexed, _)
  }
  let read_failures =
    edge_scan.read_failures(
      indexed,
      needed_modules,
      scan,
      UnreadableFile,
      probe,
    )
  let stale =
    list.flat_map(edge_list, fn(edge) {
      let #(module_name, functions, _) = edge
      case
        list.contains(read_failures.modules, module_name)
        || { has_discovery_errors && !dict.has_key(scan.found, module_name) }
      {
        True -> []
        False -> {
          let found = dict.get(scan.found, module_name) |> result.unwrap([])
          missing_functions(module_name, functions, found)
        }
      }
    })
  list.flatten([discovery_errors, read_failures.errors, parse_errors, stale])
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
  let direct = case string.starts_with(top, "albedo_ext_") {
    True -> [
      "extensions/"
      <> string.drop_start(top, 11)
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
              os_externals(parsed)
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
      <> ": the edge entry for os:"
      <> function
      <> " matches no @external declaration. Delete it from tools/lint/src/albedo_lint/rules/ownership/os_owner.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking os_owner edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking os_owner edges."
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
  os_externals(module)
  |> list.filter_map(fn(found) {
    let #(function, location) = found
    case list.any(modules, fn(path) { !allowed(path, function) }) {
      True -> Ok(os_error(function, location))
      False -> Error(Nil)
    }
  })
}

fn allowed(path: String, function: String) -> Bool {
  { path == owner && list.contains(owner_functions, function) }
  || allowed_edge(path, function)
}

fn allowed_edge(path: String, function: String) -> Bool {
  list.any(edges, fn(edge) {
    layout.within(path, edge.0) && list.contains(edge.1, function)
  })
}

fn os_externals(module: glance.Module) -> List(#(String, glance.Span)) {
  list.flat_map(module.functions, function_os_externals)
}

fn function_os_externals(
  definition: glance.Definition(glance.Function),
) -> List(#(String, glance.Span)) {
  let location = definition.definition.location
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, "os"),
          glance.String(_, function),
        ],
      ) ->
        case list.contains(env_functions, function) {
          True -> Error(Nil)
          False -> Ok(#(function, location))
        }
      _ -> Error(Nil)
    }
  })
}

fn os_error(function: String, location: glance.Span) -> rule.RuleError {
  case function {
    "cmd" ->
      rule.error(
        message: "os:cmd runs a shell command and is banned in source modules",
        details: "Use albedo_ports/subprocess (execute or run_with_environment) or albedo_ports (open/collect/kill) for argv-safe, timeout-bounded child processes.",
        location:,
      )
    "getpid" | "type" ->
      rule.error(
        message: "os:" <> function <> " is declared outside albedo_env",
        details: "Use albedo_env.os_pid() or albedo_env.os_type() instead of declaring direct os:"
          <> function
          <> " externals.",
        location:,
      )
    "find_executable" ->
      rule.error(
        message: "os:find_executable is declared outside albedo_ports",
        details: "Use albedo_ports.find_executable (or albedo_ports/subprocess.on_path) instead of declaring direct os:find_executable externals.",
        location:,
      )
    "system_time" ->
      rule.error(
        message: "os:system_time is declared outside albedo_clock",
        details: "Use albedo_clock (system_ms or system_seconds) instead of declaring direct os:system_time externals.",
        location:,
      )
    _ ->
      rule.error(
        message: "os:" <> function <> " is an unreviewed Erlang os binding",
        details: "Route OS operations through albedo_env, albedo_ports, or albedo_clock instead of declaring direct os:"
          <> function
          <> " externals.",
        location:,
      )
  }
}
