//// `albedo_env/log` (in core daemon modules) and `albedo_sdk/log` (in SDK and
//// extension modules) own daemon and extension diagnostic logging
//// (robot-docs/gleam-lint.md, "Logging ownership rule"). Raw OTP
//// `@external(erlang, "logger", ...)` logging bindings (`debug`, `info`,
//// `notice`, `warning`, `error`, `critical`, `alert`, `emergency`, `log`) are
//// refused outside `albedo_env/log`. Modules that write genuine CLI output,
//// stdout protocols, startup banners, or exact stderr contracts before
//// halting, or sit below `albedo_env`, are listed in `edges` per `gleam/io`
//// function with a reason.

import albedo_lint/edge_scan
import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import glinter/rule
import simplifile

const name = "albedo_logging_owner"

const io_module = "gleam/io"

const io_functions = ["print", "print_error", "println", "println_error"]

const logger_owner = "albedo_env/log"

const logger_module = "logger"

const logger_functions = [
  "debug", "info", "notice", "warning", "error", "critical", "alert",
  "emergency", "log", "macro_log",
]

/// Source modules allowed to call specific `gleam/io` output functions, by
/// module path. Each entry names the exact `gleam/io` functions permitted and
/// why.
pub const edges = [
  #(
    "albedo/lifecycle/server",
    ["println"],
    "prints daemon startup stage banners to stdout",
  ),
  #(
    "albedo/session/registry/maintenance",
    ["println"],
    "prints periodic expiry and kernel-budget summaries to stdout",
  ),
  #(
    "albedo/lifecycle/boot_code",
    ["println"],
    "prints early boot code snapshot and preload progress to stdout",
  ),
  #(
    "albedo/lifecycle/lifecycle",
    ["println_error"],
    "prints fatal startup refusals and parent-exit notices to stderr before halt",
  ),
  #(
    "albedo/records/storage/accounting/storage_cli",
    ["println", "println_error"],
    "CLI subcommand writing JSON protocol responses to stdout and CLI errors to stderr",
  ),
  #(
    "albedo/observation/inspection",
    ["println"],
    "prints the inspect node banner parsed by inspection callers",
  ),
  #(
    "albedo/kernel/process/restart_log",
    ["println"],
    "writes structured kernel restart lines to stdout",
  ),
  #(
    "albedo/session/registry",
    ["println"],
    "prints startup migration progress and exact shutdown drain lines asserted by e2e",
  ),
  #(
    "albedo_sdk/startup",
    ["println"],
    "prints opt-in startup timing lines to stdout",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge function no longer matches any `gleam/io` reference or
  /// unqualified import in the named module.
  StaleEdge(module: String, function: String)
  /// Reading the module's source file failed for a reason other than absence.
  UnreadableFile(path: String, reason: simplifile.FileError)
  /// The module named by `edges` could not be parsed by Glance.
  ParseError(path: String)
}

/// Checks every `#(module, functions, reason)` entry in `edge_list` against
/// the indexed first-party sources, reporting unreadable files, parse errors,
/// and stale edges.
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
              io_uses(parsed)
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
      <> ": the edge entry for gleam/io."
      <> function
      <> " matches no call, reference, or unqualified import. Delete it from tools/lint/src/albedo_lint/rules/ownership/logging_owner.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking logging_owner edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking logging_owner edges."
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
        _ ->
          list.append(
            check_module_io(module, modules),
            check_module_logger(module, modules),
          )
      }
    },
  )
}

fn check_module_io(
  module: glance.Module,
  modules: List(String),
) -> List(rule.RuleError) {
  io_uses(module)
  |> list.filter_map(fn(found) {
    let #(function, location) = found
    case list.any(modules, fn(path) { !allowed_edge(path, function) }) {
      True -> Ok(io_error(function, location))
      False -> Error(Nil)
    }
  })
}

fn check_module_logger(
  module: glance.Module,
  modules: List(String),
) -> List(rule.RuleError) {
  case list.any(modules, fn(path) { path != logger_owner }) {
    False -> []
    True -> list.flat_map(module.functions, logger_external_errors)
  }
}

fn logger_external_errors(
  definition: glance.Definition(glance.Function),
) -> List(rule.RuleError) {
  let location = definition.definition.location
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, module_name),
          glance.String(_, function),
        ],
      )
        if module_name == logger_module
      ->
        case list.contains(logger_functions, function) {
          True -> Ok(logger_error(function, location))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn allowed_edge(path: String, function: String) -> Bool {
  list.any(edges, fn(edge) {
    layout.within(path, edge.0) && list.contains(edge.1, function)
  })
}

fn io_uses(module: glance.Module) -> List(#(String, glance.Span)) {
  let qualifiers = import_qualifiers(module)
  let #(record_fields, variant_fields) = local_record_fields(module)
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == io_module {
        True ->
          list.filter_map(imported.unqualified_values, fn(value) {
            case list.contains(io_functions, value.name) {
              True -> Ok(#(value.name, imported.location))
              False -> Error(Nil)
            }
          })
        False -> []
      }
    })
  let function_accesses =
    list.flat_map(module.functions, fn(definition) {
      let local_fields =
        parameter_record_fields(definition.definition.parameters, record_fields)
      let body_fields =
        assignment_record_fields(
          definition.definition.body,
          record_fields,
          variant_fields,
        )
      let shadowed = dict.merge(local_fields, body_fields)
      expressions.in_body(definition.definition.body)
      |> matching_io_accesses(qualifiers, shadowed)
    })
  let constant_accesses =
    list.flat_map(module.constants, fn(definition) {
      expressions.within(definition.definition.value)
      |> matching_io_accesses(qualifiers, dict.new())
    })
  list.flatten([unqualified, function_accesses, constant_accesses])
}

fn matching_io_accesses(
  found: List(glance.Expression),
  qualifiers: List(String),
  shadowed: Dict(String, List(String)),
) -> List(#(String, glance.Span)) {
  list.filter_map(found, fn(expression) {
    case expression {
      glance.FieldAccess(span, glance.Variable(_, qualifier), function) ->
        case
          list.contains(qualifiers, qualifier)
          && list.contains(io_functions, function)
          && !is_shadowed_field(shadowed, qualifier, function)
        {
          True -> Ok(#(function, span))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn is_shadowed_field(
  shadowed: Dict(String, List(String)),
  local: String,
  field: String,
) -> Bool {
  case dict.get(shadowed, local) {
    Ok(fields) -> list.contains(fields, field)
    Error(Nil) -> False
  }
}

/// Maps each local custom type name and each variant constructor name to the
/// labelled fields declared on that custom type. Gleam resolves `var.field` as
/// a record field before falling back to an imported module of the same name.
fn local_record_fields(
  module: glance.Module,
) -> #(Dict(String, List(String)), Dict(String, List(String))) {
  list.fold(module.custom_types, #(dict.new(), dict.new()), fn(acc, definition) {
    let #(by_type, by_variant) = acc
    let custom = definition.definition
    let fields =
      list.flat_map(custom.variants, fn(variant) {
        list.filter_map(variant.fields, fn(field) {
          case field {
            glance.LabelledVariantField(label:, ..) -> Ok(label)
            glance.UnlabelledVariantField(_) -> Error(Nil)
          }
        })
      })
      |> list.unique
    case fields {
      [] -> acc
      _ -> {
        let next_variants =
          list.fold(custom.variants, by_variant, fn(variants, variant) {
            dict.insert(variants, variant.name, fields)
          })
        #(dict.insert(by_type, custom.name, fields), next_variants)
      }
    }
  })
}

fn parameter_record_fields(
  parameters: List(glance.FunctionParameter),
  record_fields: Dict(String, List(String)),
) -> Dict(String, List(String)) {
  list.fold(parameters, dict.new(), fn(acc, parameter) {
    case parameter.name, parameter.type_ {
      glance.Named(var),
        Some(glance.NamedType(name: type_name, module: None, ..))
      ->
        case dict.get(record_fields, type_name) {
          Ok(fields) -> dict.insert(acc, var, fields)
          Error(Nil) -> acc
        }
      _, _ -> acc
    }
  })
}

fn assignment_record_fields(
  body: List(glance.Statement),
  record_fields: Dict(String, List(String)),
  variant_fields: Dict(String, List(String)),
) -> Dict(String, List(String)) {
  list.fold(body, dict.new(), fn(acc, statement) {
    case statement {
      glance.Assignment(
        pattern: glance.PatternVariable(_, var),
        annotation: Some(glance.NamedType(name: type_name, module: None, ..)),
        ..,
      ) ->
        case dict.get(record_fields, type_name) {
          Ok(fields) -> dict.insert(acc, var, fields)
          Error(Nil) -> acc
        }
      glance.Assignment(
        pattern: glance.PatternVariable(_, var),
        value: glance.Call(_, glance.Variable(_, constructor), _),
        ..,
      )
      | glance.Assignment(
          pattern: glance.PatternVariable(_, var),
          value: glance.Variable(_, constructor),
          ..,
        ) ->
        case dict.get(variant_fields, constructor) {
          Ok(fields) -> dict.insert(acc, var, fields)
          Error(Nil) -> acc
        }
      _ -> acc
    }
  })
}

fn import_qualifiers(module: glance.Module) -> List(String) {
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition
    case imported.module == io_module, imported.alias {
      True, Some(glance.Named(alias)) -> Ok(alias)
      True, None -> Ok("io")
      _, _ -> Error(Nil)
    }
  })
}

fn io_error(function: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "gleam/io." <> function <> " bypasses the daemon logger",
    details: "Use albedo_env/log in core daemon modules or albedo_sdk/log in SDK and extension modules instead of direct gleam/io output.",
    location:,
  )
}

fn logger_error(function: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "logger:" <> function <> " bypasses albedo_env/log",
    details: "Use albedo_env/log in core daemon modules or albedo_sdk/log in SDK and extension modules instead of declaring direct OTP logger externals.",
    location:,
  )
}
