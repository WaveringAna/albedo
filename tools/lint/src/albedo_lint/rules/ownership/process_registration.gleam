//// First-party source modules (`apps/*/src`, `packages/*/src`, and
//// `extensions/*/src`) do not reach process-wide registrations, such as
//// registered names, `global`, persistent terms, named tables, application
//// environment, or `albedo_process/registry`, except for the reviewed uses in
//// `albedo_lint/registrations`. This rule reads Gleam bindings and the
//// gleam_erlang and gleam_otp naming APIs. A binding cannot show its
//// arguments, so every binding to `ets:new` or to an OTP start that accepts a
//// name counts. The Erlang source check covers `.erl` files.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/registrations
import glance
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import glinter/rule
import simplifile

const name = "albedo_process_registration"

const details =
  "Pass a capability or handle in the context instead of finding behavior through a process-wide registration. Caches, single-flight claims, subscriptions, locks, handle names, and daemon-owned services may be added to the reviewed allow-list in tools/lint/src/albedo_lint/registrations.gleam."

pub fn rule(index: Index) -> rule.Rule {
  rule_with(index, registrations.entries())
}

/// The rule with a given allow-list, for tests.
pub fn rule_with(
  index: Index,
  entries: List(registrations.Allowed),
) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let found = uses(module)
      index.paths_of(index, source)
      |> list.filter(registrations.in_scope)
      |> list.flat_map(fn(path) {
        list.filter_map(found, fn(used) {
          let #(target, span) = used
          case registrations.allowed(entries, path, target) {
            True -> Error(Nil)
            False -> Ok(finding(target, span))
          }
        })
      })
      |> list.unique
    },
  )
}

/// A problem found while verifying Gleam allow-list entries against the tree.
pub type AllowListProblem {
  /// The file is missing, out of scope, or no longer contains the target.
  StaleEntry(registrations.Allowed)
  /// Reading the file failed for a reason other than absence (`Enoent`).
  UnreadableFile(path: String, reason: simplifile.FileError)
  /// The file could not be parsed by Glance.
  ParseError(path: String)
}

type PathInspection {
  Targets(List(String))
  MissingFile
  ReadFailed(simplifile.FileError)
  ParseFailed
}

fn inspect_path(prefix: String, path: String) -> PathInspection {
  use <- bool.guard(!registrations.in_scope(path), MissingFile)
  case simplifile.read(prefix <> path) {
    Ok(source) ->
      case glance.module(source) {
        Ok(module) -> Targets(uses(module) |> list.map(fn(used) { used.0 }))
        Error(_) -> ParseFailed
      }
    Error(simplifile.Enoent) -> MissingFile
    Error(reason) -> ReadFailed(reason)
  }
}

/// Gleam allow-list entries under `root` whose file is missing, out of scope,
/// unreadable, unparseable, or no longer contains a matching binding or call.
pub fn stale_entries(
  root: String,
  entries: List(registrations.Allowed),
) -> List(AllowListProblem) {
  let prefix = case string.ends_with(root, "/") {
    True -> root
    False -> root <> "/"
  }
  let gleam_entries =
    list.filter(entries, fn(entry) { string.ends_with(entry.path, ".gleam") })
  let unique_paths =
    gleam_entries
    |> list.map(fn(entry) { entry.path })
    |> list.unique
  let inspected =
    unique_paths
    |> list.map(fn(path) { #(path, inspect_path(prefix, path)) })
  let by_path = dict.from_list(inspected)
  let file_errors =
    list.filter_map(inspected, fn(item) {
      case item {
        #(path, ReadFailed(reason)) -> Ok(UnreadableFile(path, reason))
        #(path, ParseFailed) -> Ok(ParseError(path))
        _ -> Error(Nil)
      }
    })
  let stale =
    list.filter_map(gleam_entries, fn(entry) {
      case dict.get(by_path, entry.path) {
        Ok(Targets(targets)) ->
          case list.contains(targets, entry.target) {
            True -> Error(Nil)
            False -> Ok(StaleEntry(entry))
          }
        Ok(MissingFile) | Error(Nil) -> Ok(StaleEntry(entry))
        Ok(ReadFailed(_)) | Ok(ParseFailed) -> Error(Nil)
      }
    })
  list.append(file_errors, stale)
}

pub fn describe_stale(problem: AllowListProblem) -> String {
  case problem {
    StaleEntry(entry) ->
      entry.path
      <> ": "
      <> name
      <> ": the allow-list entry for "
      <> entry.target
      <> " matches no binding or call. Delete it from tools/lint/src/albedo_lint/registrations.gleam."
    UnreadableFile(path, reason) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking registrations allow-list ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking registrations allow-list."
  }
}

fn uses(module: glance.Module) -> List(#(String, glance.Span)) {
  let aliases = aliases(module)
  let record_fields = local_record_fields(module)
  let externals =
    list.flat_map(module.functions, fn(definition) {
      let span = definition.definition.location
      list.filter_map(definition.attributes, fn(attribute) {
        case attribute {
          glance.Attribute(
            "external",
            [
              glance.Variable(_, "erlang"),
              glance.String(_, native),
              glance.String(_, function),
            ],
          ) ->
            case
              registrations.erlang_facility(native, function)
              || registrations.erlang_named_start(native, function)
            {
              True -> Ok(#(native <> ":" <> function, span))
              False -> Error(Nil)
            }
          _ -> Error(Nil)
        }
      })
    })
  let imports =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      list.filter_map(imported.unqualified_values, fn(value) {
        case registrations.gleam_facility(imported.module, value.name) {
          True -> Ok(#(imported.module <> "." <> value.name, imported.location))
          False -> Error(Nil)
        }
      })
    })
  let function_accesses =
    list.flat_map(module.functions, fn(definition) {
      let local_fields =
        parameter_record_fields(definition.definition.parameters, record_fields)
      let body_fields =
        assignment_record_fields(definition.definition.body, record_fields)
      let shadowed = dict.merge(local_fields, body_fields)
      expressions.in_body(definition.definition.body)
      |> matching_accesses(aliases, shadowed)
    })
  let constant_accesses =
    list.flat_map(module.constants, fn(definition) {
      expressions.within(definition.definition.value)
      |> matching_accesses(aliases, dict.new())
    })
  list.flatten([externals, imports, function_accesses, constant_accesses])
}

fn matching_accesses(
  found: List(glance.Expression),
  aliases: List(#(String, String)),
  shadowed: dict.Dict(String, List(String)),
) -> List(#(String, glance.Span)) {
  list.filter_map(found, fn(expression) {
    case expression {
      glance.FieldAccess(span, glance.Variable(_, local), label) ->
        case dict.get(shadowed, local) {
          Ok(fields) ->
            case list.contains(fields, label) {
              True -> Error(Nil)
              False -> module_access(aliases, local, label, span)
            }
          Error(Nil) -> module_access(aliases, local, label, span)
        }
      _ -> Error(Nil)
    }
  })
}

fn module_access(
  aliases: List(#(String, String)),
  local: String,
  label: String,
  span: glance.Span,
) -> Result(#(String, glance.Span), Nil) {
  case list.key_find(aliases, local) {
    Ok(imported) ->
      case registrations.gleam_facility(imported, label) {
        True -> Ok(#(imported <> "." <> label, span))
        False -> Error(Nil)
      }
    Error(_) -> Error(Nil)
  }
}

/// Maps each local custom type name to the labelled fields declared across its
/// variants. Gleam resolves `var.field` as a record field before falling back
/// to an imported module of the same name.
fn local_record_fields(
  module: glance.Module,
) -> dict.Dict(String, List(String)) {
  list.fold(module.custom_types, dict.new(), fn(acc, definition) {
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
      _ -> dict.insert(acc, custom.name, fields)
    }
  })
}

fn parameter_record_fields(
  parameters: List(glance.FunctionParameter),
  record_fields: dict.Dict(String, List(String)),
) -> dict.Dict(String, List(String)) {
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
  record_fields: dict.Dict(String, List(String)),
) -> dict.Dict(String, List(String)) {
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
      _ -> acc
    }
  })
}

fn finding(target: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: target <> " reaches a process-wide registration",
    details:,
    location:,
  )
}

/// Each imported module's local name, such as `process` for
/// `gleam/erlang/process`.
fn aliases(module: glance.Module) -> List(#(String, String)) {
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition
    case imported.alias {
      Some(glance.Named(alias)) -> Ok(#(alias, imported.module))
      Some(glance.Discarded(_)) -> Error(Nil)
      None ->
        case string.split(imported.module, "/") |> list.last {
          Ok(last) -> Ok(#(last, imported.module))
          Error(_) -> Error(Nil)
        }
    }
  })
}
