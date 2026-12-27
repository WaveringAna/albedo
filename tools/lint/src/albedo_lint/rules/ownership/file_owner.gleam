//// `albedo_file` owns file and path operations (`file:*`, `filename:*`,
//// `filelib:*`) in albedo and its workspace packages
//// (robot-docs/gleam-lint.md, "File ownership rule"). Modules that need
//// genuinely low-level descriptor I/O or sit below `albedo_file` in the
//// package graph are listed in `edges` per `#(erlang_module, erlang_function)`
//// with a reason, so even an edge module cannot regress to raw path or
//// whole-file bindings.

import albedo_lint/edge_scan
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/list
import gleam/result
import glinter/rule

const name = "albedo_file_owner"

const owner = "albedo_file"

const file_modules = ["file", "filename", "filelib"]

/// Modules outside `albedo_file` and `albedo_file/*` allowed to bind specific
/// low-level `file:*` or `filelib:*` operations, by module path. Each entry
/// lists the exact `#(erlang_module, erlang_function)` pairs permitted and why.
pub const edges = [
  #(
    "albedo_ports/subprocess",
    [#("filelib", "is_file")],
    "albedo_ports sits below albedo_file and does not depend on it",
  ),
  #(
    "albedo_sqlite/checkpoint",
    [
      #("file", "open"),
      #("file", "close"),
      #("file", "pread"),
      #("file", "position"),
    ],
    "albedo_sqlite does not depend on albedo_file and reads WAL frames by descriptor",
  ),
  #(
    "albedo/records/transfer/transfer_files",
    [
      #("file", "open"),
      #("file", "close"),
      #("file", "read"),
      #("file", "write"),
      #("file", "pread"),
      #("file", "pwrite"),
      #("file", "sync"),
      #("file", "datasync"),
    ],
    "streaming transfer copies, hashing, and resumable segment descriptor I/O",
  ),
  #(
    "albedo/records/transfer/codec",
    [
      #("file", "open"),
      #("file", "read"),
      #("file", "pread"),
      #("file", "write"),
      #("file", "position"),
      #("file", "sync"),
      #("file", "close"),
    ],
    "streaming binary transfer segment codec over a raw descriptor",
  ),
  #(
    "albedo/records/storage/active_output_store",
    [#("file", "open"), #("file", "pread"), #("file", "close")],
    "opens the data descriptor under the store lock before pread outside the lock",
  ),
  #(
    "albedo/lifecycle/standby_handover",
    [
      #("file", "open"),
      #("file", "write"),
      #("file", "close"),
      #("file", "set_cwd"),
    ],
    "keeps the standby relay log descriptor open and applies handover cwd",
  ),
  #(
    "albedo/lifecycle/boot_code",
    [#("file", "open"), #("file", "copy"), #("filelib", "wildcard")],
    "holds Nix store GC-root descriptors, globs code paths, and copies raw beam descriptors",
  ),
  #(
    "albedo/records/commands/shell_capture",
    [
      #("file", "open"),
      #("file", "close"),
      #("file", "pwrite"),
      #("file", "pread"),
      #("file", "position"),
      #("file", "truncate"),
      #("file", "sync"),
    ],
    "offset-addressed shell capture descriptor I/O and truncation",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge operation no longer matches any `@external` declaration in the
  /// named module.
  StaleEdge(module: String, erlang_module: String, erlang_function: String)
  /// The module named by `edges` could not be parsed by Glance.
  ParseError(path: String)
}

/// Checks every `#(erlang_module, erlang_function)` listed in `edge_list`
/// against the indexed first-party sources, reporting stale edges and parse
/// errors separately.
pub fn stale_edges(
  index: Index,
  edge_list: List(#(String, List(#(String, String)), String)),
) -> List(EdgeProblem) {
  let needed_modules = list.map(edge_list, fn(edge) { edge.0 }) |> list.unique
  let inspected =
    index.sources(index)
    |> list.filter_map(fn(file) {
      let #(path, source) = file
      use name <- result.try(layout.module_of(path))
      case list.contains(needed_modules, name) {
        False -> Error(Nil)
        True ->
          Ok(
            #(name, case glance.module(source) {
              Ok(parsed) -> Ok(file_externals(parsed))
              Error(_) -> Error(path)
            }),
          )
      }
    })
  let scan = edge_scan.collect(inspected, [], list.append)
  let parse_errors =
    list.map(scan.failures, fn(failure) { ParseError(failure.1) })
  let failed_modules = list.map(scan.failures, fn(failure) { failure.0 })
  let stale =
    list.flat_map(edge_list, fn(edge) {
      let #(module_name, pairs, _) = edge
      case list.contains(failed_modules, module_name) {
        True -> []
        False -> {
          let found = dict.get(scan.found, module_name) |> result.unwrap([])
          missing_pairs(module_name, pairs, found)
        }
      }
    })
  list.append(parse_errors, stale)
}

fn missing_pairs(
  module_name: String,
  pairs: List(#(String, String)),
  found: List(#(String, String)),
) -> List(EdgeProblem) {
  list.filter_map(pairs, fn(pair) {
    case list.contains(found, pair) {
      True -> Error(Nil)
      False -> Ok(StaleEdge(module_name, pair.0, pair.1))
    }
  })
}

pub fn describe_stale(problem: EdgeProblem) -> String {
  case problem {
    StaleEdge(module:, erlang_module:, erlang_function:) ->
      module
      <> ": "
      <> name
      <> ": the edge entry for "
      <> erlang_module
      <> ":"
      <> erlang_function
      <> " matches no @external declaration. Delete it from tools/lint/src/albedo_lint/rules/ownership/file_owner.gleam."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking file_owner edges."
  }
}

fn file_externals(module: glance.Module) -> List(#(String, String)) {
  list.flat_map(module.functions, fn(definition) {
    list.filter_map(definition.attributes, fn(attribute) {
      case attribute {
        glance.Attribute(
          "external",
          [
            glance.Variable(_, "erlang"),
            glance.String(_, erlang_module),
            glance.String(_, erlang_function),
          ],
        ) ->
          case list.contains(file_modules, erlang_module) {
            True -> Ok(#(erlang_module, erlang_function))
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  })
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
        |> list.filter(fn(path) { !is_owner(path) })
      case modules {
        [] -> []
        _ -> {
          let checked =
            rule.new(name:)
            |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
              on_function(definition, span, modules)
            })
          rule.visit_module(module:, schema: checked, source:).0
        }
      }
    },
  )
}

fn is_owner(path: String) -> Bool {
  layout.within(path, owner) || layout.within(path, owner <> "/")
}

fn allowed_edge(
  path: String,
  erlang_module: String,
  erlang_function: String,
) -> Bool {
  list.any(edges, fn(edge) {
    layout.within(path, edge.0)
    && list.contains(edge.1, #(erlang_module, erlang_function))
  })
}

fn on_function(
  definition: glance.Definition(glance.Function),
  span: glance.Span,
  modules: List(String),
) -> List(rule.RuleError) {
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, erlang_module),
          glance.String(_, erlang_function),
        ],
      ) ->
        case
          list.contains(file_modules, erlang_module)
          && list.any(modules, fn(path) {
            !allowed_edge(path, erlang_module, erlang_function)
          })
        {
          True ->
            Ok(rule.error(
              message: erlang_module
                <> ":"
                <> erlang_function
                <> " is a file/path external outside albedo_file. "
                <> guidance(erlang_module, erlang_function),
              details: "Use albedo_file, albedo_file/info, or albedo_file/revision instead of declaring direct Erlang file/filename/filelib bindings.",
              location: span,
            ))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn guidance(module: String, function: String) -> String {
  case module, function {
    "file", "open" | "file", "read" | "file", "close" ->
      "For sequential reads, use albedo_file.with_reader. It closes the descriptor after the callback."
    "file", "read_file" -> "Use albedo_file.read or albedo_file.read_detailed."
    _, _ -> "Use albedo_file, albedo_file/info, or albedo_file/revision."
  }
}
